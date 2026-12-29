import CryptoKit
import Darwin
import Foundation
import Metal
import llama

// The app prefixes each bounded JSON line with a decimal sequence and tab.
// Standalone invocation without --ready retains plain JSON lines.
private enum Failure: Error { case model, request, decode, interrupted }

// Some macOS guests expose a virtual Metal device that accepts compilation
// but stalls on model evaluation. Select the CPU before backend registration.
private func configureDevice() throws -> Bool {
    var guest: Int32 = 0
    var size = MemoryLayout.size(ofValue: guest)
    let virtualMachine = sysctlbyname("kern.hv_vmm_present", &guest, &size, nil, 0) == 0 && guest != 0
    if !virtualMachine, let device = MTLCreateSystemDefaultDevice(), !device.name.lowercased().contains("virtual") {
        return true
    }
    guard setenv("GGML_METAL_DEVICES", "0", 1) == 0 else { throw Failure.model }
    return false
}

private func checkedFile(_ path: String, digest: String) throws -> UnsafeMutablePointer<FILE> {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Failure.model }
    do {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_mode & 0o022 == 0, st.st_size > 0, st.st_size < 1_000_000_000 else { throw Failure.model }
        var hasher = SHA256()
        // Reuse a fixed buffer so the checksum pass doesn't hold a second
        // copy of the mapped weights until the process exits.
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure.model }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
        }
        guard hasher.finalize().map({ String(format: "%02x", $0) }).joined() == digest,
              lseek(fd, 0, SEEK_SET) == 0, let file = fdopen(fd, "rb") else { throw Failure.model }
        return file
    } catch {
        close(fd)
        throw error
    }
}

private final class Engine {
    private let model: OpaquePointer
    private let vocab: OpaquePointer
    private let useMetal: Bool
    private var context: OpaquePointer?
    private let count = 3
    private let maxNewTokens = 28
    private struct Word {
        let id: llama_token
        let piece: String
    }
    // Index only model vocabulary, never words from the conversation. Build
    // this once on the first mid-word completion, outside the UI process.
    private var words: [UInt16: [Word]]?

    private func wordIndex(interrupted: () -> Bool) throws -> [UInt16: [Word]] {
        guard !interrupted() else { throw Failure.interrupted }
        if let words { return words }
        var result: [UInt16: [Word]] = [:]
        var buffer = [CChar](repeating: 0, count: 32)
        for id in 0..<llama_vocab_n_tokens(vocab) {
            // Bound cancellation delay without polling for every vocabulary item.
            if id % 256 == 0, interrupted() { throw Failure.interrupted }
            if llama_vocab_is_control(vocab, id) { continue }
            let size = llama_token_to_piece(vocab, id, &buffer, Int32(buffer.count), 0, false)
            guard size > 0 else { continue }
            let bytes = buffer.prefix(Int(size)).lazy.map { UInt8(bitPattern: $0) }
            guard let key = Self.wordKey(bytes) else { continue }
            let piece = String(decoding: bytes, as: UTF8.self)
            result[key, default: []].append(Word(id: id, piece: piece))
        }
        guard !interrupted() else { throw Failure.interrupted }
        words = result
        return result
    }

    private static func wordKey<Bytes: Collection>(_ bytes: Bytes) -> UInt16? where Bytes.Element == UInt8 {
        let space = bytes.first == 32
        let letters = bytes.dropFirst(space ? 1 : 0)
        guard let first = letters.first, letters.allSatisfy({ (97...122).contains($0 | 32) }) else { return nil }
        return UInt16(first) + (space ? 256 : 0)
    }

    // A partial word often tokenizes differently from the word the writer
    // means. Back up to its boundary and constrain the next token to words
    // that start with the exact bytes already typed.
    private func wordChoices(_ draft: String, interrupted: () -> Bool) throws -> (fragment: String, choices: LazyFilterSequence<[Word]>)? {
        let fragment = String(draft[(draft.lastIndex(of: " ") ?? draft.startIndex)...])
        guard fragment.utf8.count <= 32, let key = Self.wordKey(fragment.utf8) else { return nil }
        guard let candidates = try wordIndex(interrupted: interrupted)[key] else { return nil }
        let matching = candidates.lazy.filter { $0.piece.hasPrefix(fragment) }
        guard matching.contains(where: { $0.piece.count > fragment.count }) else { return nil }
        return (fragment, matching)
    }

    init(file: UnsafeMutablePointer<FILE>, useMetal: Bool) throws {
        var options = llama_model_default_params()
        options.n_gpu_layers = useMetal ? -1 : 0
        guard let model = llama_model_load_from_file_ptr(file, options),
              let vocab = llama_model_get_vocab(model) else { throw Failure.model }
        self.model = model
        self.vocab = vocab
        self.useMetal = useMetal
    }

    deinit {
        if let context { llama_free(context) }
        llama_model_free(model)
    }

    func signalWhenReady() throws {
        _ = try prepare(1)
        try FileHandle.standardOutput.write(contentsOf: Data([0x06]))
    }

    // The normal case only needs a small buffer. Grow for long histories.
    private func prepare(_ length: Int, interrupted: () -> Bool = { false }) throws -> OpaquePointer {
        guard !interrupted() else { throw Failure.interrupted }
        if let context {
            let capacity = Int(llama_n_ctx_seq(context))
            // Keep a neighboring bucket warm. A large chat should not hold
            // its full allocation through a series of medium-sized requests.
            if capacity >= length, capacity < 2048 || length > capacity / 4 { return context }
        }
        if let context { llama_free(context); self.context = nil }
        var options = llama_context_default_params()
        options.n_seq_max = UInt32(count)
        options.kv_unified = true
        // Size the shared cache for the full tokenized input and all
        // three continuations. Short chats need only the first bucket.
        options.n_ctx = 512
        while options.n_ctx < length { options.n_ctx *= 2 }
        options.n_batch = 512
        options.n_ubatch = 512
        options.n_outputs_max = UInt32(count)
        let threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
        options.n_threads = threads
        options.n_threads_batch = threads
        guard !interrupted() else { throw Failure.interrupted }
        guard let context = llama_init_from_model(model, options) else { throw Failure.model }
        self.context = context
        guard llama_n_ctx_seq(context) >= length else { throw Failure.decode }
        return context
    }

    // Only fixed framing can produce special tokens. A message that includes
    // a role marker stays ordinary text, even when it exactly matches the template.
    private func tokenize(_ text: String, special: Bool = false, interrupted: () -> Bool) throws -> [llama_token] {
        guard !interrupted() else { throw Failure.interrupted }
        guard !text.isEmpty else { return [] }
        let bytes = text.utf8.count
        var ids = [llama_token](repeating: 0, count: bytes + 16)
        let n = llama_tokenize(vocab, text, Int32(bytes), &ids, Int32(ids.count), false, special)
        guard n >= 0 else { throw Failure.request }
        ids.removeLast(ids.count - Int(n))
        return ids
    }

    private func tokens(for fields: [String], prefix: String, reserved: Int, interrupted: () -> Bool) throws -> [llama_token] {
        var head = try tokenize("<|startoftext|><|im_start|>system\n", special: true, interrupted: interrupted)
        head += try tokenize(fields[0], interrupted: interrupted)
        let earlier = try tokenize(fields[1], interrupted: interrupted)
        let role = try tokenize("<|im_end|>\n<|im_start|>user\n", special: true, interrupted: interrupted)
        let target = try tokenize(fields[2], interrupted: interrupted)
        var end = try tokenize("<|im_end|>\n<|im_start|>assistant\n", special: true, interrupted: interrupted)
        end += try tokenize(prefix, interrupted: interrupted)
        let room = 32_768 - count * maxNewTokens - reserved - head.count - role.count - end.count
        guard room > 0 else { throw Failure.request }
        // Keep all received text outside the system message. Consecutive
        // user messages separate background from the actual reply target.
        if !earlier.isEmpty, room > target.count + role.count {
            head += role
            head += earlier.suffix(room - target.count - role.count)
        }
        head += role
        head += target.suffix(room)
        return head + end
    }

    private func sampler(_ index: Int) throws -> UnsafeMutablePointer<llama_sampler> {
        guard let s = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { throw Failure.model }
        if index == 0 {
            llama_sampler_chain_add(s, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(s, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab), 32, 1.1, 0.05, 0.22))
            llama_sampler_chain_add(s, llama_sampler_init_top_k(32))
            llama_sampler_chain_add(s, llama_sampler_init_top_p(0.91, 1))
            llama_sampler_chain_add(s, llama_sampler_init_temp(index == 1 ? 0.63 : 0.76))
            llama_sampler_chain_add(s, llama_sampler_init_dist(UInt32.random(in: 0..<UInt32.max)))
        }
        return s
    }

    func replies(to fields: [String], signalProgress: Bool, interrupted: () -> Bool) throws -> [String] {
        do {
            return try generateReplies(to: fields, signalProgress: signalProgress, interrupted: interrupted)
        } catch Failure.interrupted {
            return []
        }
    }

    private func generateReplies(to fields: [String], signalProgress: Bool, interrupted: () -> Bool) throws -> [String] {
        guard fields.count == 4 || (fields.count == 5 && ["word", "continue"].contains(fields[4])) else { throw Failure.request }
        guard !interrupted() else { return [] }
        let isDraft = fields.count == 5
        let prefix = fields[3]
        let word = try (isDraft && fields[4] == "word" ? wordChoices(prefix, interrupted: interrupted) : nil)
        let original = try tokenize(word?.fragment ?? "", interrupted: interrupted)
        let input = try tokens(for: fields, prefix: String(prefix.dropLast(word?.fragment.count ?? 0)), reserved: original.count, interrupted: interrupted)
        let ctx = try prepare(input.count + count * maxNewTokens + original.count, interrupted: interrupted)
        guard !interrupted() else { return [] }
        guard let batch = llama_batch_ext_init(ctx), let memory = llama_get_memory(ctx) else { throw Failure.model }
        var samplers: [UnsafeMutablePointer<llama_sampler>] = []
        defer {
            for s in samplers { llama_sampler_free(s) }
            llama_batch_ext_free(batch)
            llama_memory_clear(memory, true)
        }
        func add(_ token: llama_token, position: Int32, sequence: Int, logits: Bool) throws -> Int32 {
            let index = llama_batch_ext_add_token(batch, Int32(sequence), token)
            var pos = position
            guard index >= 0, llama_batch_ext_set_pos(batch, index, &pos),
                  !logits || llama_batch_ext_set_output_logits(batch, index, true) else { throw Failure.decode }
            return index
        }
        var lastProgress = ContinuousClock.now
        func evaluate() throws {
            guard !interrupted() else { throw Failure.interrupted }
            guard llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { throw Failure.decode }
            // Report completed work only. A slow CPU can take longer on
            // three continuations than on the initial batch of input.
            if signalProgress, lastProgress.duration(to: .now) >= .seconds(4) {
                try FileHandle.standardOutput.write(contentsOf: Data([0x16]))
                lastProgress = .now
            }
        }
        // A full prompt on a CPU can exceed the inactivity timeout before
        // the first decode returns. Check cancellation and report completed
        // work between smaller batches. Keep the short Metal path in one pass.
        let batchSize = useMetal ? (input.count > 512 ? 128 : 512) : 16
        for start in stride(from: 0, to: input.count, by: batchSize) {
            if interrupted() { return [] }
            llama_batch_ext_clear(batch)
            let end = min(input.count, start + batchSize)
            for i in start..<end {
                // Only the final prompt token predicts a reply. Intermediate
                // batches need the model state but no vocabulary scores.
                _ = try add(input[i], position: Int32(i), sequence: 0, logits: i == input.count - 1)
            }
            try evaluate()
        }

        var completedPrefix = prefix
        var nextPosition = input.count
        guard !interrupted() else { return [] }
        if let word {
            guard let logits = llama_get_logits_ith(ctx, -1),
                  let best = word.choices.max(by: { logits[Int($0.id)] < logits[Int($1.id)] }) else { throw Failure.decode }
            // Slang and names can span several tokens. If the original split
            // is more likely, keep it rather than forcing a dictionary word.
            let keepSplit = original.count > 1 && logits[Int(original[0])] > logits[Int(best.id)]
            let selected = keepSplit ? original : [best.id]
            if !keepSplit { completedPrefix += best.piece.dropFirst(word.fragment.count) }
            llama_batch_ext_clear(batch)
            for (index, id) in selected.enumerated() {
                _ = try add(id, position: Int32(nextPosition + index), sequence: 0, logits: index == selected.count - 1)
            }
            try evaluate()
            nextPosition += selected.count
        }

        // Share one prompt evaluation. Decode three separate continuations in
        // the same batch and drop each sequence as soon as its reply ends.
        guard !interrupted() else { return [] }
        for i in 0..<count {
            samplers.append(try sampler(i))
            if i != 0 { llama_memory_seq_cp(memory, 0, Int32(i), -1, -1) }
        }
        var output = [Data](repeating: Data(), count: count)
        var piece = [CChar](repeating: 0, count: 1024)
        var indices = [Int32](repeating: -1, count: count)
        var active = Array(0..<count)
        for step in 0..<maxNewTokens {
            if interrupted() { return [] }
            llama_batch_ext_clear(batch)
            var next = [Int]()
            next.reserveCapacity(active.count)
            for i in active {
                let token = llama_sampler_sample(samplers[i], ctx, indices[i])
                guard token >= 0, token < llama_vocab_n_tokens(vocab) else { throw Failure.decode }
                if step == 0 {
                    // Encourage different openings without rerunning the chat.
                    llama_get_logits_ith(ctx, -1)?[Int(token)] -= 9
                }
                if llama_vocab_is_eog(vocab, token) { continue }
                let size = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, false)
                guard size > 0 else { output[i].removeAll(); continue }
                // Only this piece can contain a new line break. Stop at the
                // first one without copying or rescanning the earlier bytes.
                let ended = piece.withUnsafeBytes { raw in
                    let bytes = raw.prefix(Int(size))
                    let end = bytes.firstIndex(of: 10) ?? bytes.endIndex
                    output[i].append(contentsOf: bytes[..<end])
                    return end != bytes.endIndex
                }
                if ended { continue }
                if step >= 3, let last = output[i].last, [33, 46, 63].contains(last) { continue }
                if step == maxNewTokens - 1 { output[i].removeAll(); continue }
                indices[i] = try add(token, position: Int32(nextPosition + step), sequence: i, logits: true)
                next.append(i)
            }
            if next.isEmpty { break }
            active = next
            try evaluate()
        }
        guard !interrupted() else { return [] }
        return output.enumerated().compactMap { index, bytes in
            guard let text = String(data: bytes, encoding: .utf8) else { return nil }
            guard isDraft else { return text }
            // Sampling alternative first letters within a partial word can
            // produce broken spellings. Keep the most likely join only.
            if index > 0, completedPrefix.last?.isLetter == true, text.first?.isLetter == true { return nil }
            return completedPrefix + text
        }
    }
}

// Read directly from the pipe. Buffered line readers may consume the next
// newline, hiding a cancellation from poll() during a long prompt evaluation.
private func serve(_ engine: Engine, signalReady: Bool) throws {
    if signalReady { try engine.signalWhenReady() }
    var lastID: UInt64 = 0
    var input = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    func interrupted() -> Bool {
        // Only a blank line cancels a decode. A standalone caller can have
        // another JSON line waiting, so preserve its first byte for the reader.
        if let first = input.first { return first == 10 }
        var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&fd, 1, 0) > 0, fd.revents & Int16(POLLIN) != 0 else { return false }
        var byte: UInt8 = 0
        guard read(STDIN_FILENO, &byte, 1) == 1 else { return false }
        input.append(byte)
        return byte == 10
    }
    while true {
        let n = read(STDIN_FILENO, &buffer, buffer.count)
        if n == 0 { return }
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Failure.request }
        input.append(contentsOf: buffer[..<n])
        guard input.count <= 1_048_577 else { throw Failure.request }
        while let end = input.firstIndex(of: 10) {
            let line = input[..<end]
            input.removeSubrange(...end)
            if line.isEmpty { continue }
            try autoreleasepool {
                // Parse the prefix even when cancellation is already buffered.
                // Every completed request has exactly one tagged reply.
                var payload = line
                var bytes = Data()
                if signalReady {
                    guard let tab = line.firstIndex(of: 9),
                          line.distance(from: line.startIndex, to: tab) <= 20,
                          let id = UInt64(String(decoding: line[..<tab], as: UTF8.self)),
                          id > lastID, line[..<tab].elementsEqual(String(id).utf8) else { throw Failure.request }
                    lastID = id
                    bytes.append(contentsOf: line[...tab])
                    payload = line[line.index(after: tab)...]
                }
                let replies: [String]
                if input.first == 10 {
                    // The request and its cancellation arrived together.
                    input.removeFirst()
                    replies = []
                } else {
                    let fields = try JSONDecoder().decode([String].self, from: payload)
                    replies = try engine.replies(to: fields, signalProgress: signalReady, interrupted: interrupted)
                }
                bytes.append(try JSONEncoder().encode(replies))
                bytes.append(10)
                try FileHandle.standardOutput.write(contentsOf: bytes)
            }
        }
    }
}

private func run() throws {
    let useMetal = try configureDevice()
    if CommandLine.arguments.dropFirst().first == "--check-runtime" {
        guard CommandLine.arguments.count == 2 else { throw Failure.request }
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
        defer { llama_backend_free() }
        guard let sampler = llama_sampler_init_greedy() else { throw Failure.model }
        llama_sampler_free(sampler)
        print("Inference device selection: " + (useMetal ? "Metal" : "CPU"))
        return
    }
    let ready = CommandLine.arguments.count == 4 && CommandLine.arguments[3] == "--ready"
    guard CommandLine.arguments.count == 3 || ready else { throw Failure.request }
    let file = try checkedFile(CommandLine.arguments[1], digest: CommandLine.arguments[2])
    defer { fclose(file) }
    llama_log_set({ _, _, _ in }, nil)
    llama_backend_init()
    defer { llama_backend_free() }
    try serve(Engine(file: file, useMetal: useMetal), signalReady: ready)
}

do { try run() } catch { exit(1) }
