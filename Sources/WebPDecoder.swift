import CryptoKit
import Foundation
import JavaScriptCore

/// Serializes access to the embed's WebAssembly decoder across all four panes.
actor WebPDecoder {
    static let shared = WebPDecoder()
    private var decode: JSValue?

    func unpack(_ image: Data, origin: String) async throws -> Data {
        try Task.checkCancellation()
        if decode == nil {
            guard let url = URL(string: origin + "sc-decoder-worker-v3.js?v=1") else {
                throw ResolveError.invalidResponse
            }
            let page = try await Net.loadPage(url, referer: origin)
            try Task.checkCancellation()
            guard page.status == 200 else { throw ResolveError.invalidResponse }
            if decode == nil { decode = try Self.makeDecoder(script: page.body) }
        }
        guard let decode, let context = decode.context,
              let output = decode.call(withArguments: [try Self.bytes(image, in: context)]),
              output.isObject, let object = JSValueToObject(context.jsGlobalContextRef, output.jsValueRef, nil)
        else { throw ResolveError.invalidResponse }
        let length = JSObjectGetTypedArrayByteLength(context.jsGlobalContextRef, object, nil)
        guard length >= 376, length <= 32 * 1024 * 1024, length % 188 == 0,
              let bytes = JSObjectGetTypedArrayBytesPtr(context.jsGlobalContextRef, object, nil)
        else { throw ResolveError.invalidResponse }
        let result = withExtendedLifetime(output) { Data(bytes: bytes, count: length) }
        guard result[0] == 0x47, result[188] == 0x47 else { throw ResolveError.invalidResponse }
        return result
    }

    private static func bytes(_ data: Data, in context: JSContext) throws -> JSValue {
        let ctx = context.jsGlobalContextRef
        guard let array = JSObjectMakeTypedArray(ctx, kJSTypedArrayTypeUint8Array, data.count, nil),
              let buffer = JSObjectGetTypedArrayBytesPtr(ctx, array, nil) else { throw ResolveError.invalidResponse }
        data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
        return JSValue(jsValueRef: array, in: context)
    }

    // Only load the same pinned binary as the TV relay. Never evaluate downloaded JavaScript.
    static func makeDecoder(script: String) throws -> JSValue {
        guard let start = script.range(of: "const DECODER_BINARY = [")?.upperBound,
              let end = script[start...].range(of: "].join(")?.lowerBound,
              let binary = Data(base64Encoded: String(script[start..<end]), options: .ignoreUnknownCharacters),
              SHA256.hash(data: binary).map({ String(format: "%02x", $0) }).joined() ==
                "68242283dbf327a948cbc3c18ec940cd4d1c4ba5cbbc935a42e406d33b703b0b",
              let context = JSContext(),
              let factory = context.evaluateScript(adapter),
              let function = factory.call(withArguments: [try bytes(binary, in: context)]),
              function.isObject else { throw ResolveError.invalidResponse }
        return function
    }

    private static let adapter = """
    (binary => {
        const invoke = (index, ...args) => api.__indirect_function_table.get(index)(...args);
        const fail = () => { throw new Error("Invalid media"); };
        const api = new WebAssembly.Instance(new WebAssembly.Module(binary), {
            env: {
                invoke_ii: invoke, invoke_iii: invoke, invoke_iiii: invoke,
                invoke_vi: invoke, invoke_vii: invoke, invoke_viii: invoke,
                exit: fail, _emscripten_throw_longjmp: fail,
                emscripten_resize_heap(size) {
                    if (size > 128 * 1024 * 1024) return 0;
                    api.memory.grow(Math.ceil((size - api.memory.buffer.byteLength) / 65536));
                    return 1;
                }
            },
            wasi_snapshot_preview1: {
                environ_sizes_get(count, length) {
                    const view = new DataView(api.memory.buffer);
                    view.setUint32(count, 0, true);
                    view.setUint32(length, 0, true);
                    return 0;
                },
                environ_get: () => 0, fd_close: fail, fd_write: fail, fd_seek: fail
            }
        }).exports;
        api.__wasm_call_ctors();
        return image => {
            const start = Date.now();
            const job = api.sh_client_media_create(image.length, start);
            if (!job) return null;
            try {
                new Uint8Array(api.memory.buffer, api.sh_client_media_input(job), image.length).set(image);
                while (Date.now() - start < 8000) {
                    const state = api.sh_client_media_step(job, Date.now());
                    if (state < 0) break;
                    if (state === 1) {
                        const size = api.sh_client_media_length(job);
                        if (size < 376 || size > 32 * 1024 * 1024 || size % 188) break;
                        return new Uint8Array(api.memory.buffer, api.sh_client_media_output(job), size).slice();
                    }
                }
                return null;
            } finally {
                api.sh_client_media_destroy(job);
            }
        };
    })
    """
}
