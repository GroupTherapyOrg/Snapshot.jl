// Snapshot shim — the wasm-island slider "server", running in this tab.
//
// Pluto's exported HTML has slider_server_url set, so its stock frontend
// (SliderServerClient.js) does:
//   GET <url>/bondconnections/<notebook_hash>          -> msgpack bond graph
//   GET <url>/staterequest/<notebook_hash>/<b64bonds>  -> msgpack {patches}
//   (or POST <url>/staterequest/<notebook_hash>/ with msgpack body)
// We intercept window.fetch BEFORE the editor boots and answer both locally:
// bond connections from the manifest, staterequests by calling the
// WasmTarget-compiled island of the matching bond group and shaping the same
// patches a real PlutoSliderServer would send. Zero Pluto frontend
// modification. No Julia. No network (beyond CDN assets).
//
// Manifest (islands.json, next to this script):
//   { groups: [{ wasm, bonds: [{name, type: int|float|bool, initial}],
//                cells: [{id, fn}] }] }
// Bond args are passed to each cell export in manifest order; bonds the
// client hasn't touched yet fall back to their initial values.

(() => {
    "use strict"

    // Scope this runtime to its enclosing `.snap-notebook` fragment when embedded
    // (allowing multiple notebooks to run simultaneously on one Therapy page), or
    // to `document` for standalone pages.
    const root = (document.currentScript && document.currentScript.closest &&
                  document.currentScript.closest(".snap-notebook")) || document
    const runtimes = (window.__snapshotIslandRuntimes ||= new Map())
    for (const [k, rt] of Array.from(runtimes.entries())) {
        if (k !== document && !k.isConnected) {
            rt?.dispose?.()
            runtimes.delete(k)
        }
    }
    if (root === document) {
        // Standalone page: retire any previous document runtime before taking
        // ownership of fetch/render globals.
        window.__snapshotIslandRuntime?.dispose?.()
    } else {
        runtimes.get(root)?.dispose?.()
    }
    const runtime = { disposed: false, dispose: null, root }
    runtimes.set(root, runtime)
    window.__snapshotIslandRuntime = runtime

    const find_mount = (id) => root === document
        ? document.getElementById("out-" + id)
        : root.querySelector(`[id="out-${id}"]`)
    const find_pluto_cell = (id) => root.querySelector(`pluto-cell[id="${id}"]`)
    const find_pluto_cell_output = (id) => root.querySelector(`pluto-cell[id="${id}"] pluto-output > div`)

    // ─── minimal msgpack (subset: nil/bool/int/float/str/bin/array/map) ───
    const mp = {
        decode(u8) {
            let i = 0
            const td = new TextDecoder()
            const view = new DataView(u8.buffer, u8.byteOffset, u8.byteLength)
            const read = () => {
                const b = u8[i++]
                if (b < 0x80) return b // positive fixint
                if (b >= 0xe0) return b - 0x100 // negative fixint
                if (b >= 0xa0 && b <= 0xbf) return str(b - 0xa0)
                if (b >= 0x90 && b <= 0x9f) return arr(b - 0x90)
                if (b >= 0x80 && b <= 0x8f) return map(b - 0x80)
                switch (b) {
                    case 0xc0: return null
                    case 0xc2: return false
                    case 0xc3: return true
                    case 0xd4: return ext(1)
                    case 0xd5: return ext(2)
                    case 0xd6: return ext(4)
                    case 0xd7: return ext(8)
                    case 0xd8: return ext(16)
                    case 0xc7: return ext(u8[i++])
                    case 0xc4: return bin(u8[i++])
                    case 0xc5: return bin(u16())
                    case 0xc6: return bin(u32())
                    case 0xca: { const v = view.getFloat32(i); i += 4; return v }
                    case 0xcb: { const v = view.getFloat64(i); i += 8; return v }
                    case 0xcc: return u8[i++]
                    case 0xcd: return u16()
                    case 0xce: return u32()
                    case 0xcf: { const v = view.getBigUint64(i); i += 8; return v }
                    case 0xd0: { const v = view.getInt8(i); i += 1; return v }
                    case 0xd1: { const v = view.getInt16(i); i += 2; return v }
                    case 0xd2: { const v = view.getInt32(i); i += 4; return v }
                    case 0xd3: { const v = view.getBigInt64(i); i += 8; return v }
                    case 0xd9: return str(u8[i++])
                    case 0xda: return str(u16())
                    case 0xdb: return str(u32())
                    case 0xdc: return arr(u16())
                    case 0xdd: return arr(u32())
                    case 0xde: return map(u16())
                    case 0xdf: return map(u32())
                    default: throw new Error("msgpack: unsupported byte 0x" + b.toString(16))
                }
            }
            const u16 = () => { const v = view.getUint16(i); i += 2; return v }
            const u32 = () => { const v = view.getUint32(i); i += 4; return v }
            const str = (n) => { const s = td.decode(u8.subarray(i, i + n)); i += n; return s }
            const bin = (n) => { const v = u8.slice(i, i + n); i += n; return v }
            const ext = (n) => {
                const type = view.getInt8(i); i += 1
                if (type === 0x0d && n === 8) {   // Pluto Date ext: epoch ms i64
                    const ms = view.getBigInt64(i); i += 8
                    return { __pluto_date_ms: ms.toString() }
                }
                const v = u8.slice(i, i + n); i += n
                return { __ext: type, data: Array.from(v) }
            }
            const arr = (n) => { const a = new Array(n); for (let k = 0; k < n; k++) a[k] = read(); return a }
            const map = (n) => { const m = {}; for (let k = 0; k < n; k++) { const key = read(); m[key] = read() } return m }
            return read()
        },
        encode(value) {
            const chunks = []
            const te = new TextEncoder()
            const enc = (v) => {
                if (v === null || v === undefined) chunks.push(new Uint8Array([0xc0]))
                else if (typeof v === "boolean") chunks.push(new Uint8Array([v ? 0xc3 : 0xc2]))
                else if (typeof v === "number" && Number.isInteger(v)) encInt(v)
                else if (typeof v === "number") { const b = new Uint8Array(9); b[0] = 0xcb; new DataView(b.buffer).setFloat64(1, v); chunks.push(b) }
                else if (typeof v === "bigint") { const b = new Uint8Array(9); b[0] = 0xd3; new DataView(b.buffer).setBigInt64(1, v); chunks.push(b) }
                else if (typeof v === "string") encStr(v)
                else if (Array.isArray(v)) { encArrHdr(v.length); v.forEach(enc) }
                else if (v instanceof Uint8Array) { encBinHdr(v.length); chunks.push(v) }
                else { const keys = Object.keys(v); encMapHdr(keys.length); keys.forEach((k) => { encStr(k); enc(v[k]) }) }
            }
            const encInt = (v) => {
                if (v >= 0 && v < 0x80) chunks.push(new Uint8Array([v]))
                else if (v < 0 && v >= -32) chunks.push(new Uint8Array([0x100 + v]))
                else { const b = new Uint8Array(9); b[0] = 0xd3; new DataView(b.buffer).setBigInt64(1, BigInt(v)); chunks.push(b) }
            }
            const encStr = (s) => {
                const u = te.encode(s)
                if (u.length < 32) chunks.push(new Uint8Array([0xa0 | u.length]))
                else if (u.length < 0x100) chunks.push(new Uint8Array([0xd9, u.length]))
                else { const b = new Uint8Array(3); b[0] = 0xda; new DataView(b.buffer).setUint16(1, u.length); chunks.push(b) }
                chunks.push(u)
            }
            const encArrHdr = (n) => {
                if (n < 16) chunks.push(new Uint8Array([0x90 | n]))
                else { const b = new Uint8Array(3); b[0] = 0xdc; new DataView(b.buffer).setUint16(1, n); chunks.push(b) }
            }
            const encMapHdr = (n) => {
                if (n < 16) chunks.push(new Uint8Array([0x80 | n]))
                else { const b = new Uint8Array(3); b[0] = 0xde; new DataView(b.buffer).setUint16(1, n); chunks.push(b) }
            }
            const encBinHdr = (n) => {
                if (n < 0x100) chunks.push(new Uint8Array([0xc4, n]))
                else { const b = new Uint8Array(3); b[0] = 0xc5; new DataView(b.buffer).setUint16(1, n); chunks.push(b) }
            }
            enc(value)
            const total = chunks.reduce((s, c) => s + c.length, 0)
            const out = new Uint8Array(total)
            let off = 0
            for (const c of chunks) { out.set(c, off); off += c.length }
            return out
        },
    }

    const b64url_decode = (s) => {
        const b64 = s.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (s.length % 4)) % 4)
        const bin = atob(b64)
        const u8 = new Uint8Array(bin.length)
        for (let i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i)
        return u8
    }

    // ─── manifest + lazy per-group wasm loading ───
    const raw_fetch = window.__snapshotFetchRouter
        ? window.__snapshotFetchRouter.raw_fetch
        : window.fetch
    const orig_fetch = (...args) => raw_fetch.apply(window, args)
    const install_fetch_router = (handler) => {
        let router = window.__snapshotFetchRouter
        if (!router) {
            const handlers = new Set()
            const dispatch = (resource, options) => {
                const url = typeof resource === "string" ? resource : (resource?.href ?? resource?.url ?? "")
                const active = Array.from(handlers).reverse()
                for (const h of active) {
                    const res = h(resource, options, url, orig_fetch)
                    if (res !== null) return res
                }
                return raw_fetch.call(window, resource, options)
            }
            router = {
                raw_fetch,
                orig_fetch,
                dispatch,
                handlers,
                add(h) {
                    if (handlers.size === 0 && window.fetch !== dispatch) window.fetch = dispatch
                    handlers.add(h)
                },
                remove(h) {
                    handlers.delete(h)
                    if (handlers.size === 0) {
                        if (window.fetch === dispatch) window.fetch = raw_fetch
                        if (window.__snapshotFetchRouter === router) delete window.__snapshotFetchRouter
                    }
                },
            }
            window.__snapshotFetchRouter = router
        }
        router.add(handler)
        return () => router.remove(handler)
    }

    // Directory exports resolve files next to this script. Portable single-file
    // exports install the same bytes in an explicit in-document JSON asset registry,
    // avoiding every file:// fetch without maintaining a second runtime.
    const read_embedded_assets = () => {
        if (window.__snapshotEmbeddedAssets) return window.__snapshotEmbeddedAssets
        const el = document.getElementById("snapshot-embedded-assets")
        if (el && el.tagName === "SCRIPT" && el.type === "application/json") {
            const files = JSON.parse(el.textContent || "{}")
            const reg = Object.freeze({ files: Object.freeze(files) })
            window.__snapshotEmbeddedAssets = reg
            return reg
        }
        return null
    }
    const embedded_assets = read_embedded_assets()
    const is_lean_export = root !== document || !!embedded_assets ||
        !!(document.currentScript && document.currentScript.hasAttribute &&
           document.currentScript.hasAttribute("data-therapy-rerun"))
    const needs_fetch_hook = !is_lean_export || typeof window.pluto_slider_server_url === "string"
    const assets_base = embedded_assets ? null : new URL(".", document.currentScript.src)
    const embedded_bytes = (name) => {
        const encoded = embedded_assets?.files?.[name]
        if (typeof encoded !== "string") throw new Error(`embedded Snapshot asset missing: ${name}`)
        const binary = atob(encoded)
        const bytes = new Uint8Array(binary.length)
        for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i)
        return bytes
    }
    const embedded_text = (name) => {
        const entry = embedded_assets?.files?.[name]
        if (entry === undefined) throw new Error(`embedded Snapshot asset missing: ${name}`)
        return typeof entry === "string" ? new TextDecoder().decode(embedded_bytes(name)) : JSON.stringify(entry)
    }
    const embedded_json = (name) => {
        const entry = embedded_assets?.files?.[name]
        if (entry === undefined) throw new Error(`embedded Snapshot asset missing: ${name}`)
        return typeof entry === "string" ? JSON.parse(embedded_text(name)) : entry
    }

    let manifest_promise = null
    const load_manifest = () => {
        if (!manifest_promise) {
            manifest_promise = (embedded_assets
                ? Promise.resolve(embedded_json("islands.json"))
                : orig_fetch(new URL("islands.json", assets_base)).then((r) => {
                    if (!r.ok) throw new Error(`could not load islands.json: HTTP ${r.status}`)
                    return r.json()
                }))
                .then((m) => {
                    console.log(`🏝️ islands manifest: ${m.groups.length} group(s)`, m)
                    m.groups.forEach((g, idx) => {
                        g._idx = idx
                        g._instance = null
                        g._render_tail = Promise.resolve()
                        g._last_bonds = undefined
                        g._initial_key = JSON.stringify((g.bonds ?? []).map((b) => b.initial ?? null))
                        g._activated = false
                    })
                    return m
                })
                .catch((e) => {
                    manifest_promise = null
                    throw e
                })
        }
        return manifest_promise
    }

    // Shared font atlas (font dedup): when the manifest carries `fonts_url`, the
    // Makie font atlas lives in ONE shared file (referenced by URL) instead of
    // being inlined into every notebook or group. Fetch + parse it once, cached.
    let shared_fonts_promise = null
    const load_shared_fonts = (m) => {
        if (!m || !m.fonts_url) return Promise.resolve([])
        if (!shared_fonts_promise) {
            shared_fonts_promise = (embedded_assets
                ? Promise.resolve(embedded_json(m.fonts_url))
                : orig_fetch(new URL(m.fonts_url, assets_base)).then((r) => {
                    if (!r.ok) throw new Error(`could not load ${m.fonts_url}: HTTP ${r.status}`)
                    return r.json()
                }))
                .catch((e) => {
                    shared_fonts_promise = null
                    throw e
                })
        }
        return shared_fonts_promise
    }

    const load_group = (group) => {
        if (!group._instance) {
            const p = (async () => {
                // builtins: WasmTarget emits wasm:js-string imports for string
                // production (axis labels, string(::Complex/::Float64)).
                const compile_options = { builtins: ['js-string'] }
                const m = await load_manifest()
                let mod
                if (embedded_assets) {
                    mod = await WebAssembly.compile(embedded_bytes(group.wasm), compile_options)
                } else {
                    const response = await orig_fetch(new URL(group.wasm, assets_base))
                    if (!response.ok) throw new Error(`could not load ${group.wasm}: HTTP ${response.status}`)
                    // compileStreaming is the fast path, but it deliberately rejects
                    // responses without Content-Type: application/wasm. Small local
                    // servers and some static hosts may label .wasm as generic
                    // binary data. Retry through compile() on raw bytes.
                    try {
                        mod = await WebAssembly.compileStreaming(response.clone(), compile_options)
                    } catch (stream_error) {
                        try {
                            mod = await WebAssembly.compile(await response.arrayBuffer(), compile_options)
                        } catch (compile_error) {
                            try { compile_error.cause ??= stream_error } catch {}
                            throw compile_error
                        }
                    }
                }
                // canvas provider (E-004): groups with figure/image cells resolve
                // canvas2d glue from group.canvas_glue or manifest.canvas_glue.
                let canvas2d = null
                const raw_glue = group.canvas_glue ??
                    (group.cells?.some((c) => c.kind === "canvas") ? m.canvas_glue : null)
                if (raw_glue) {
                    const ctx_proxy = new Proxy({}, {
                        get: (_, prop) => {
                            const c = group._ctx
                            const v = c ? c[prop] : undefined
                            return typeof v === "function" ? v.bind(c) : v
                        },
                        set: (_, prop, val) => { const c = group._ctx; if (c) c[prop] = val; return true },
                    })
                    const factory = new Function(raw_glue + "\nreturn { canvas2d_imports, canvas2d_load_fonts: typeof canvas2d_load_fonts === 'function' ? canvas2d_load_fonts : null, create_back_buffer: typeof canvas2d_create_back_buffer === 'function' ? canvas2d_create_back_buffer : null, present_frame: typeof canvas2d_present_frame === 'function' ? canvas2d_present_frame : null };")()
                    group._canvas_api = factory
                    canvas2d = factory.canvas2d_imports(ctx_proxy)
                    if (factory.canvas2d_load_fonts) {
                        try {
                            // fonts are inline (group.canvas_fonts) OR externalized to a
                            // shared file (manifest.fonts_url) — the dedup path.
                            const _fonts = group.canvas_fonts != null
                                ? (typeof group.canvas_fonts === "string" ? JSON.parse(group.canvas_fonts) : group.canvas_fonts)
                                : await load_shared_fonts(m)
                            if (Array.isArray(_fonts) && _fonts.length > 0) {
                                await factory.canvas2d_load_fonts(_fonts)
                            }
                        } catch (e) { console.warn("🏝️ canvas font load failed:", e) }
                    }
                }
                const tape = createSnapshotTape()
                const imports = {}
                for (const imp of WebAssembly.Module.imports(mod)) {
                    if (imp.module === "wasm:js-string") continue   // provided by builtins
                    ;(imports[imp.module] ||= {})[imp.name] =
                        imp.module === "snapshot_io" ? tape.imports[imp.name]
                        : imp.module === "Math" ? Math[imp.name]
                        : imp.module === "canvas2d" && canvas2d ? canvas2d[imp.name]
                        : () => 0
                }
                const ex = (await WebAssembly.instantiate(mod, imports)).exports
                console.log(`🏝️ island loaded: ${group.wasm} [${group.bonds.map((b) => b.name).join(", ")}]`)
                return { ex, tape, canvas_api: group._canvas_api ?? null }
            })().catch((e) => {
                if (group._instance === p) group._instance = null
                throw e
            })
            group._instance = p
        }
        return group._instance
    }

    // WasmTarget currently emits WasmGC modules that use the standardized
    // JavaScript string builtins. A browser that predates those builtins can
    // still move an ordinary HTML slider, but it cannot instantiate the
    // adjacent island: the server-rendered output then appears "stuck". Keep
    // this feature-based (the real module compile is the probe), not UA-based,
    // and turn that otherwise cryptic CompileError into an actionable message.
    const runtime_failure_message = (e) => {
        const detail = (e && e.message) || String(e)
        if (e instanceof WebAssembly.CompileError ||
            /js-string|string builtins/i.test(detail)) {
            return "this browser could not compile the WebAssembly island. " +
                "Snapshot currently requires WebAssembly JavaScript string builtins " +
                "(Chrome or Edge 130+, Firefox 134+, Safari 26.2+, or another browser with equivalent support). " +
                "Update the browser and reload the page. Technical detail: " + detail
        }
        return "the compiled island threw while rendering in your browser: " + detail
    }

    //__BRIDGE_TAPE_JS__

    // ─── Snapshot tape marshalling: JS value -> tagged tree -> snapshot_io tape ───
    const _dv = new DataView(new ArrayBuffer(8))
    const f64bits_of = (v) => {
        _dv.setFloat64(0, Number(v))
        return String(BigInt.asIntN(64, _dv.getBigUint64(0)))
    }
    const f32bits_of = (v) => {
        _dv.setFloat32(0, Number(v))
        return String(_dv.getUint32(0))
    }
    // runtime JS value (msgpack-decoded or manifest initial) -> tagged exact tree
    const value_tree = (d, v) => {
        switch (d.k) {
            case "int": {
                if (typeof v === "boolean") return { x: v ? "1" : "0" }
                if (typeof v === "bigint") return { x: v.toString() }
                if (typeof v === "number") return { x: Number.isFinite(v) ? String(Math.round(v)) : "0" }
                if (v === null || v === undefined || v === "") return { x: "0" }
                const n = Number(v)
                return { x: Number.isFinite(n) ? String(Math.round(n)) : "0" }
            }
            case "bits": {
                const nv = (v === null || v === undefined || v === "") ? NaN : Number(v)
                return { x: d.w === 32 ? f32bits_of(nv) : f64bits_of(nv) }
            }
            case "char": return { x: String(typeof v === "string" ? v.codePointAt(0) : Number(v)) }
            case "str": return { s: String(v) }
            case "vec": return { a: (Array.isArray(v) ? v : []).map((x) => value_tree(d.el, x)) }
            case "mat": {
                if (v && typeof v === "object" && !Array.isArray(v) && Array.isArray(v.a)) {
                    return { r: Number(v.r), c: Number(v.c), a: v.a.map((x) => value_tree(d.el, x)) }
                }
                const rows = Array.isArray(v) ? v : []
                const r = rows.length
                const c = r > 0 && Array.isArray(rows[0]) ? rows[0].length : 0
                const flat = []
                for (let i = 0; i < r; i++) {
                    const row = Array.isArray(rows[i]) ? rows[i] : []
                    for (let j = 0; j < c; j++) flat.push(value_tree(d.el, row[j]))
                }
                return { r, c, a: flat }
            }
            case "fields": {
                if (v && v.__pluto_date_ms !== undefined) {
                    // msgpack Date ext -> Julia DateTime: instant ms = epoch ms + UNIXEPOCH
                    const jl = BigInt(v.__pluto_date_ms) + 62135683200000n
                    const wrap = (dd) => dd.k === "int" ? { x: jl.toString() } : { f: [wrap(dd.fs[0].d)] }
                    return wrap(d)
                }
                if (Array.isArray(v) && v.length !== d.fs.length) {
                    throw new Error("bond field arity mismatch: got array of length " + v.length + ", expected " + d.fs.length)
                }
                const vals = Array.isArray(v)
                    ? v
                    : d.names
                    ? d.names.map((n) => v?.[n])
                    : Object.values(v ?? {})
                return { f: d.fs.map((fd, i) => value_tree(fd.d, vals[i])) }
            }
            default: throw new Error("bad desc kind " + d.k)
        }
    }
    //__TREE_BODY_JS__

    // Tagged tree -> readable HTML string (for the lean __pi_renderAll path,
    // which sets innerHTML; the legacy Pluto path keeps the object tree via mime).
    const _esc_tree = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    const _decode_str = (s) => {
        if (typeof s === "string") return s
        try { return new TextDecoder().decode(new Uint8Array(s)) }
        catch (e) { return String.fromCharCode.apply(null, s) }
    }
    // Emit Pluto's OWN tree DOM (pluto-tree / pluto-tree-items.<kind> / p-r / p-k /
    // p-v) so frontend/treeview.css (ported verbatim into pluto-output.css) styles
    // it 1-1.
    const _tree_pluto = (kind, items) => {
        let rows = ""
        items.forEach((el, i) => {
            rows += "<p-r><p-k>" + (i + 1) + "</p-k><p-v>" + tree_to_html(el) + "</p-v></p-r>"
        })
        return '<pluto-tree class="collapsed ' + kind + '">' +
               "<pluto-tree-prefix></pluto-tree-prefix>" +
               '<pluto-tree-items class="' + kind + '">' + rows + "</pluto-tree-items></pluto-tree>"
    }
    const _tree_body_to_html = (b) => {
        if (b == null) return ""
        if (typeof b === "string") return _esc_tree(b)
        if (typeof b === "object" && Array.isArray(b.elements)) {
            const kind = _esc_tree(b.type ?? "Array")
            const plong = _esc_tree(b.prefix ?? "")
            const pshort = _esc_tree(b.prefix_short ?? "")
            const prefix_html = (plong || pshort)
                ? '<pluto-tree-prefix><span class="long">' + plong + '</span><span class="short">' + pshort + '</span></pluto-tree-prefix>'
                : "<pluto-tree-prefix></pluto-tree-prefix>"
            let rows = ""
            for (const el of b.elements) {
                if (el === "more") {
                    rows += '<pluto-tree-more class="disabled"></pluto-tree-more>'
                    continue
                }
                if (!Array.isArray(el) || el.length < 2) continue
                const k = el[0]
                const inner = el[1]
                const cbody = Array.isArray(inner) && inner.length >= 1 ? inner[0] : inner
                const cmime = Array.isArray(inner) && inner.length >= 2 ? inner[1] : "text/plain"
                const vhtml = (cmime === "application/vnd.pluto.tree+object" || (cbody && typeof cbody === "object" && Array.isArray(cbody.elements)))
                    ? _tree_body_to_html(cbody)
                    : _esc_tree(cbody)
                rows += "<p-r><p-k>" + _esc_tree(k) + "</p-k><p-v>" + vhtml + "</p-v></p-r>"
            }
            return '<pluto-tree class="collapsed ' + kind + '">' +
                   prefix_html +
                   '<pluto-tree-items class="' + kind + '">' + rows + "</pluto-tree-items></pluto-tree>"
        }
        return _esc_tree(String(b))
    }
    const tree_to_html = (t, desc = null) => {
        if (t == null) return ""
        if (desc != null) {
            if ((desc.k === "vec" || desc.k === "fields") && desc.leaf !== "datetime") {
                return _tree_body_to_html(pluto_tree_body(desc, t))
            }
            return _esc_tree(_tree_leaf(desc, t))
        }
        if ("x" in t) return _esc_tree(t.x)
        if ("s" in t) return '"' + _esc_tree(_decode_str(t.s)) + '"'
        if ("a" in t) return _tree_pluto("Array", t.a)
        if ("f" in t) return _tree_pluto("Tuple", t.f)
        return _esc_tree(String(t))
    }

    const msgpack_response = (u8) =>
        new Response(u8, { status: 200, headers: { "Content-Type": "application/msgpack" } })

    // ─── the local slider "server" (hybrid: non-island groups fall through) ───
    const handle_bondconnections = async (passthrough) => {
        const m = await load_manifest()
        // full graph (manifest.bond_graph covers fallback groups too)
        const graph = { ...(m.bond_graph ?? {}) }
        for (const g of m.groups) {
            const names = g.bonds.map((b) => b.name)
            for (const name of names) graph[name] = names
        }
        return msgpack_response(mp.encode(graph))
    }

    // ─── shared render core ───
    // Run a group's cells with bond values from `get_raw(name)` and return
    // [{id, kind, body}]. Used by BOTH the Pluto staterequest path and the lean
    // Therapy __pi_renderAll path -> one marshalling implementation, no drift.
    const render_group_cells = (group, get_raw) => {
      // Serialize every invocation so overlapping input events can never
      // interleave the tape or redirect canvas draws into another frame's context.
      const run = group._render_tail.catch(() => {}).then(async () => {
        const { ex, tape, canvas_api } = await load_group(group)
        const deep_eq = (a, b) => JSON.stringify(a) === JSON.stringify(b)
        const bond_trees = group.bonds.map((b) => {
            let v = get_raw(b.name)
            if (v !== undefined && b.transform) {
                const hit = b.transform.find((pair) => deep_eq(pair[0], v))
                if (hit) v = hit[1]
            }
            return { desc: b.desc, tree: value_tree(b.desc, v ?? b.initial) }
        })
        const load_args = () => {
            tape.reset()
            for (let i = 0; i < bond_trees.length; i++) {
                tape.pushTree(bond_trees[i].desc, bond_trees[i].tree)
            }
        }
        // Render a complete frame into a detached back buffer. Presentation is a
        // separate operation: lean pages copy this buffer into a permanently
        // mounted canvas on the next animation frame. No PNG encode or DOM swap.
        const render_canvas = (cell) => {
            const w = Number(cell.desc?.w ?? 640), h = Number(cell.desc?.h ?? 480)
            const cv = canvas_api?.create_back_buffer
                ? canvas_api.create_back_buffer(w, h)
                : typeof OffscreenCanvas === "function"
                  ? new OffscreenCanvas(w, h)
                  : document.createElement("canvas")
            cv.width = w
            cv.height = h
            group._ctx = cv.getContext("2d")
            load_args()
            try { ex[cell.fn]() } finally { group._ctx = null }
            return { frame: cv, w, h, present_frame: canvas_api?.present_frame ?? null }
        }
        return group.cells.map((cell) => {
            try {
                if (cell.kind === "tree") {
                    load_args()
                    ex[cell.fn]()
                    const walked = tape.readTree(cell.desc)
                    const body = pluto_tree_body(cell.desc, walked)
                    return { id: cell.id, kind: cell.kind, body, html: _tree_body_to_html(body) }
                }
                if (cell.kind === "canvas")
                    return { id: cell.id, kind: cell.kind, ...render_canvas(cell) }
                load_args()
                ex[cell.fn]()
                const s = tape.readString()
                return { id: cell.id, kind: cell.kind, body: s, html: s }
            } catch (err) {
                group._ctx = null
                return { id: cell.id, kind: cell.kind, group, error: err }
            }
        })
      })
      group._render_tail = run.then(() => undefined, () => undefined)
      return run
    }

    // The classic Pluto staterequest protocol can only carry serialized HTML.
    // Keep that compatibility path isolated; the lean/static runtime below never
    // encodes frames and therefore never replaces its visible canvas.
    const legacy_canvas_html = (cell) => {
        const cv = document.createElement("canvas")
        cv.width = cell.w
        cv.height = cell.h
        cv.getContext("2d").drawImage(cell.frame, 0, 0)
        return `<img class="wasmmakie-island" width="${cell.w}" height="${cell.h}" src="${cv.toDataURL()}">`
    }

    const handle_staterequest = async (bonds_u8, passthrough) => {
        const m = await load_manifest()
        const bonds = mp.decode(bonds_u8)
        const sent = Object.keys(bonds)
        const group = m.groups.find((g) => g.bonds.some((b) => sent.includes(b.name)))
        if (!group) {
            // not an island group — let the precomputed staterequest files /
            // live slider server (if any) answer over the network
            console.log("🏝️ staterequest passthrough (fallback group):", sent)
            return passthrough()
        }
        console.log("🏝️ staterequest served by wasm island:", bonds)
        const cells = await render_group_cells(group, (name) => bonds[name]?.value)
        // Patch shape mirrors a real PSS staterequest response exactly
        // (run_bonds_get_patches → Firebasey.diff): body + output.last_run_timestamp
        // (which CellOutput uses to invalidate) + persist_js_state + logs + runtime.
        const patches = []
        for (const cell of cells) {
            const body = cell.error
                ? `<div class="markdown ${WARN_CLASS}"><div class="snap-card"><p class="snap-card-title">Runtime error</p><div class="snap-why">${_esc_tree(runtime_failure_message(cell.error))}</div></div></div>`
                : cell.kind === "canvas" ? legacy_canvas_html(cell) : cell.body
            patches.push({ op: "replace", path: ["cell_results", cell.id, "logs"], value: [] })
            patches.push({ op: "replace", path: ["cell_results", cell.id, "output", "body"], value: body })
            patches.push({ op: "replace", path: ["cell_results", cell.id, "output", "persist_js_state"], value: true })
            patches.push({ op: "replace", path: ["cell_results", cell.id, "output", "last_run_timestamp"], value: Date.now() / 1000 })
            patches.push({ op: "replace", path: ["cell_results", cell.id, "runtime"], value: 1000 })
        }
        return msgpack_response(mp.encode({ patches }))
    }

    // ─── lean Therapy runtime: drive islands directly from HTML inputs ───
    // ─── lean-page frame scheduler ───
    // One stable visible canvas per cell, detached back buffers, and one atomic
    // presentation phase per browser frame. Rapid slider events coalesce to the
    // newest complete bond snapshot; obsolete renders are discarded, never shown.
    let lean_seq = 0
    let lean_latest = {}
    let lean_running = false
    let lean_scheduled = false
    let lean_raf_id = null
    let lean_waiters = []
    let lazy_observer = null
    let lazy_target_groups = null
    const find_bond_els = (name) => Array.from(root.querySelectorAll("bond[def]")).filter((el) => el.getAttribute("def") === name)
    const is_near_viewport = (el, margin) => {
        if (!el || !el.getBoundingClientRect) return true
        const r = el.getBoundingClientRect()
        if (r.width === 0 && r.height === 0 && r.top === 0 && r.bottom === 0) return false
        const vh = window.innerHeight || document.documentElement.clientHeight || 800
        return r.top <= vh + margin && r.bottom >= -margin
    }
    const ensure_lazy_observer = (m) => {
        if (lazy_observer || !m?.groups?.length) return
        if (typeof IntersectionObserver !== "function") {
            m.groups.forEach((g) => { g._activated = true })
            return
        }
        lazy_target_groups = new WeakMap()
        lazy_observer = new IntersectionObserver((entries) => {
            let activated_any = false
            for (const entry of entries) {
                if (!entry.isIntersecting) continue
                const list = lazy_target_groups?.get(entry.target) ?? []
                for (const g of list) {
                    if (!g._activated) {
                        g._activated = true
                        activated_any = true
                    }
                }
                lazy_observer?.unobserve(entry.target)
            }
            if (activated_any && !runtime.disposed) schedule_lean_render()
        }, { rootMargin: "300px 0px" })
        for (const g of m.groups) {
            const targets = []
            for (const c of g.cells ?? []) {
                const mount = find_mount(c.id)
                if (mount) {
                    targets.push(mount)
                    if (mount.parentElement) targets.push(mount.parentElement)
                }
            }
            for (const b of g.bonds ?? []) {
                for (const el of find_bond_els(b.name)) targets.push(el)
            }
            if (!targets.length) {
                g._activated = true
                continue
            }
            for (const el of targets) {
                if (is_near_viewport(el, 300)) g._activated = true
                const list = lazy_target_groups.get(el) ?? []
                if (!list.includes(g)) list.push(g)
                lazy_target_groups.set(el, list)
                lazy_observer.observe(el)
            }
        }
    }
    const group_bond_key = (group, values) =>
        JSON.stringify((group.bonds ?? []).map((b) => {
            const v = values?.[b.name]
            return v === undefined ? (b.initial ?? null) : v
        }))

    const on_animation_frame = (f) => new Promise((resolve) =>
        requestAnimationFrame(() => {
            if (!runtime.disposed) f()
            resolve()
        }))

    const clear_mount_warnings = (mount) => {
        if (!mount) return
        mount.querySelectorAll("." + WARN_CLASS).forEach((w) => w.remove())
    }

    const present_canvas = (cell, mount, seq) => {
        clear_mount_warnings(mount)
        let front = mount.querySelector("canvas.wasmmakie-island, canvas")
        if (!front) {
            front = document.createElement("canvas")
            mount.replaceChildren(front)
        }
        front.classList.add("wasmmakie-island")
        if (front.width !== cell.w) front.width = cell.w
        if (front.height !== cell.h) front.height = cell.h
        if (cell.present_frame) {
            cell.present_frame(front, cell.frame, cell.w, cell.h, seq)
        } else {
            const ctx = front.getContext("2d")
            ctx.setTransform(1, 0, 0, 1, 0, 0)
            ctx.clearRect(0, 0, cell.w, cell.h)
            ctx.drawImage(cell.frame, 0, 0)
            front.dataset.wasmmakieDone = "1"
            front.dataset.wasmmakieFrame = String(seq)
            // Older exported notebooks may embed WasmMakie glue from before
            // canvas2d_present_frame existed. The compatibility presenter must
            // expose the same observable commit contract as the canonical
            // provider so coalescing remains measurable and testable.
            front.dataset.wasmmakiePresentation = String(
                Number(front.dataset.wasmmakiePresentation || 0) + 1)
        }
    }

    const show_cell_failure = (cell_id, group, e) => {
        const mount = find_mount(cell_id)
        if (!mount) return
        clear_mount_warnings(mount)
        const norm_group = group ? {
            bonds: (group.bonds ?? []).map((b) => typeof b === "string" ? b : b.name),
            arg_types: group.arg_types,
        } : null
        mount.prepend(warning_node({
            id: cell_id,
            reasons: [],
            diag: { kind: "runtime", construct: runtime_failure_message(e) },
        }, norm_group))
    }

    const show_runtime_failure = (group, e) => {
        console.warn("🏝️ island render failed:", e)
        for (const cell of group.cells ?? []) {
            show_cell_failure(cell.id, group, e)
        }
    }

    const schedule_lean_render = () => {
        if (runtime.disposed || lean_scheduled || lean_running) return
        lean_scheduled = true
        lean_raf_id = requestAnimationFrame(() => {
            lean_raf_id = null
            if (!runtime.disposed) run_lean_render()
        })
    }

    const run_lean_render = async () => {
        lean_scheduled = false
        if (runtime.disposed || lean_running) return
        lean_running = true
        const seq = lean_seq
        const snapshot = lean_latest
        const values = snapshot.values
        const dirty_bond = snapshot.dirtyBond
        const rendered = []
        const failures = []
        const committed = []
        let fatal = null
        try {
            const m = await load_manifest()
            ensure_lazy_observer(m)
            for (const group of m.groups) {
                if (dirty_bond && (group.bonds ?? []).some((b) => b.name === dirty_bond)) {
                    group._activated = true
                }
                const key = group_bond_key(group, values)
                if (!group._activated && key !== group._initial_key) {
                    group._activated = true
                }
                if (!group._activated || key === group._last_bonds) continue
                try {
                    const cells = await render_group_cells(group, (name) => values[name])
                    rendered.push(...cells)
                    committed.push([group, key])
                } catch (e) {
                    failures.push([group, e])
                }
            }
            // A newer input arrived while wasm was drawing, or runtime disposed.
            // Keep the old visible frame intact and discard obsolete back buffers.
            if (!runtime.disposed && seq === lean_seq) {
                await on_animation_frame(() => {
                    for (const [group, key] of committed) group._last_bonds = key
                    for (const c of rendered) {
                        const mount = find_mount(c.id)
                        if (!mount) continue
                        if (c.error) {
                            console.warn("🏝️ cell render failed:", c.id, c.error)
                            show_cell_failure(c.id, c.group, c.error)
                        } else if (c.kind === "canvas") {
                            present_canvas(c, mount, seq)
                        } else {
                            clear_mount_warnings(mount)
                            mount.innerHTML = c.html ?? c.body
                        }
                    }
                    for (const [group, e] of failures) show_runtime_failure(group, e)
                })
                const done = lean_waiters.filter((w) => w.seq <= seq)
                lean_waiters = lean_waiters.filter((w) => w.seq > seq)
                done.forEach((w) => w.resolve())
            }
        } catch (e) {
            fatal = e
            console.warn("🏝️ island scheduler failed:", e)
        } finally {
            lean_running = false
            if (runtime.disposed) {
                lean_waiters.splice(0).forEach((w) => w.resolve())
            } else if (fatal && seq === lean_seq) {
                const done = lean_waiters.filter((w) => w.seq <= seq)
                lean_waiters = lean_waiters.filter((w) => w.seq > seq)
                done.forEach((w) => w.reject(fatal))
            } else if (seq !== lean_seq) schedule_lean_render()
        }
    }

    // The lean exported page calls this with a complete bond snapshot. The
    // returned promise resolves when that snapshot—or a newer superseding one—
    // has been presented, preserving the existing host contract.
    const render_all = (bondValues, dirtyBond = null) => {
        if (runtime.disposed) return Promise.resolve()
        lean_latest = { values: bondValues, dirtyBond }
        const seq = ++lean_seq
        const promise = new Promise((resolve, reject) => lean_waiters.push({ seq, resolve, reject }))
        schedule_lean_render()
        return promise
    }

    if (root !== document) root.__pi_renderAll = render_all
    window.__pi_renderAll = render_all

    let uninstall_fetch = null
    if (needs_fetch_hook) {
        const fetch_handler = (resource, options, url, passthrough_orig) => {
            const passthrough = () => passthrough_orig(resource, options)
            const wrap = (p) => p.catch((e) => { console.error("🏝️ shim error, passing through:", e); return passthrough() })
            const m_get = url.match(/staterequest\/[^/]+\/([^/?]+)/)
            if (m_get) return wrap(handle_staterequest(b64url_decode(m_get[1]), passthrough))
            if (/staterequest\/[^/]+\/?(\?|$)/.test(url) && options?.method === "POST")
                return wrap(handle_staterequest(new Uint8Array(options.body), passthrough))
            if (/bondconnections\/[^/]+\/?$/.test(url)) return wrap(handle_bondconnections(passthrough))
            return null
        }
        uninstall_fetch = install_fetch_router(fetch_handler)
    }

    // ─── fallback-warning chrome ───
    // Cells that are part of a @bind group but did NOT make it into a wasm
    // island get a Pluto-native admonition (the `!!! warning` styling that
    // Pluto's own CSS already ships), with the precise compile/oracle reasons
    // in an expander. Driven by report.json; gated by manifest.fallback_warnings
    // (hybrid setups with a live/precompute backend disable it — those cells
    // ARE interactive, just not via wasm).
    const WARN_CLASS = "pss-island-fallback-warning"
    const DISABLED_BOND_CLASS = "pss-island-fallback-bond"

    // Token-themed card styles: DaisyUI --color-* variables (shipped by the export
    // head) with plain fallbacks so the classic Pluto export renders fine too.
    const CARD_CSS = `
    .${WARN_CLASS} .snap-card{border:1px solid color-mix(in srgb, var(--color-warning,#f59e0b) 45%, transparent);
      border-left:4px solid var(--color-warning,#f59e0b);border-radius:.55rem;
      background:color-mix(in srgb, var(--color-warning,#f59e0b) 7%, var(--color-base-100,#fff));
      color:var(--color-base-content,#1f2937);padding:.8rem 1rem;margin:.45rem 0;font-size:.86em;line-height:1.45}
    .${WARN_CLASS} .snap-card-head{display:flex;align-items:center;justify-content:space-between;gap:.6rem;flex-wrap:wrap;margin:0 0 .45rem}
    .${WARN_CLASS} .snap-card-title{font-weight:700;display:flex;align-items:center;gap:.45rem;margin:0}
    .${WARN_CLASS} .snap-origin-badge{display:inline-flex;align-items:center;gap:.3rem;border-radius:999px;
      padding:.14rem .55rem;font-family:ui-monospace,monospace;font-size:.8em;font-weight:600;
      color:var(--color-base-content,#1f2937);
      background:color-mix(in srgb, var(--color-warning,#f59e0b) 18%, var(--color-base-100,#fff));
      border:1px solid color-mix(in srgb, var(--color-warning,#f59e0b) 45%, transparent)}
    .${WARN_CLASS} .snap-origin-badge.is-link{cursor:pointer;
      color:color-mix(in srgb, var(--color-primary,#3b82f6) 70%, var(--color-base-content,#1f2937));
      background:color-mix(in srgb, var(--color-primary,#3b82f6) 14%, var(--color-base-100,#fff));
      border-color:color-mix(in srgb, var(--color-primary,#3b82f6) 42%, transparent)}
    .${WARN_CLASS} .snap-origin-badge.is-link:hover{text-decoration:underline}
    .${WARN_CLASS} .snap-meta{margin:0 0 .45rem;font-size:.93em}
    .${WARN_CLASS} .snap-chip{display:inline-block;border-radius:.35rem;padding:.05rem .45rem;margin:0 .2rem .2rem 0;
      font-family:ui-monospace,monospace;font-size:.85em;
      background:color-mix(in srgb, var(--color-primary,#3b82f6) 12%, var(--color-base-100,#fff));
      border:1px solid color-mix(in srgb, var(--color-primary,#3b82f6) 30%, transparent)}
    .${WARN_CLASS} .snap-headline{font-weight:650;margin:.3rem 0 .25rem;font-size:.98em}
    .${WARN_CLASS} .snap-headline code{font-family:ui-monospace,monospace;font-size:.94em;
      padding:.05rem .32rem;border-radius:.3rem;
      background:color-mix(in srgb, var(--color-base-content,#1f2937) 9%, transparent)}
    .${WARN_CLASS} .snap-why{margin:.3rem 0 .45rem;padding:.45rem .65rem;border-radius:.4rem;
      background:var(--color-base-200,#f4f4f5);font-family:ui-monospace,monospace;font-size:.88em;
      white-space:pre-wrap;overflow-x:auto}
    .${WARN_CLASS} .snap-preview{margin:.45rem 0;border-radius:.45rem;overflow:hidden;
      border:1px solid color-mix(in srgb, var(--color-base-content,#1f2937) 14%, transparent);
      background:var(--color-base-200,#f4f4f5)}
    .${WARN_CLASS} .snap-preview.is-clickable{cursor:pointer}
    .${WARN_CLASS} .snap-preview.is-clickable:hover{border-color:color-mix(in srgb, var(--color-primary,#3b82f6) 50%, transparent)}
    .${WARN_CLASS} .snap-preview-bar{display:flex;align-items:center;justify-content:space-between;gap:.5rem;
      padding:.28rem .6rem;font-size:.8em;font-weight:600;
      background:color-mix(in srgb, var(--color-base-content,#1f2937) 6%, var(--color-base-200,#f4f4f5));
      border-bottom:1px solid color-mix(in srgb, var(--color-base-content,#1f2937) 10%, transparent)}
    .${WARN_CLASS} .snap-preview-jump{color:color-mix(in srgb, var(--color-primary,#3b82f6) 70%, var(--color-base-content,#1f2937));font-weight:600}
    .${WARN_CLASS} .snap-preview-lines{margin:0;padding:.3rem 0;font-family:ui-monospace,monospace;font-size:.84em;line-height:1.45;tab-size:4;overflow-x:auto}
    .${WARN_CLASS} .snap-preview-row{display:flex;align-items:baseline;padding:0 .65rem;white-space:pre}
    .${WARN_CLASS} .snap-preview-row.is-active{background:color-mix(in srgb, var(--color-warning,#f59e0b) 22%, transparent);
      box-shadow:inset 3px 0 0 var(--color-warning,#f59e0b);font-weight:600}
    .${WARN_CLASS} .snap-preview-ln{display:inline-block;min-width:2.1rem;padding-right:.65rem;
      text-align:right;user-select:none;opacity:.55}
    .${WARN_CLASS} .snap-preview-row.is-active .snap-preview-ln{opacity:.95}
    .${WARN_CLASS} .snap-section-label{font-size:.78em;font-weight:700;text-transform:uppercase;
      letter-spacing:.04em;opacity:.7;margin:.5rem 0 .2rem}
    .${WARN_CLASS} .snap-stack{list-style:none;margin:0 0 .45rem;padding:0;font-family:ui-monospace,monospace;font-size:.84em}
    .${WARN_CLASS} .snap-stack li{display:flex;align-items:baseline;gap:.45rem;flex-wrap:wrap;padding:.12rem 0}
    .${WARN_CLASS} .snap-stack-idx{opacity:.55;min-width:1.4rem}
    .${WARN_CLASS} .snap-stack-fn{font-weight:600}
    .${WARN_CLASS} .snap-stack-loc{opacity:.82}
    .${WARN_CLASS} .snap-stack-loc.is-link{cursor:pointer;color:color-mix(in srgb, var(--color-primary,#3b82f6) 70%, var(--color-base-content,#1f2937));text-decoration:underline dotted;opacity:1}
    .${WARN_CLASS} .snap-prov{margin:0 0 .45rem;padding-left:1.1rem;font-family:ui-monospace,monospace;font-size:.81em;opacity:.88}
    .${WARN_CLASS} .snap-prov li{margin:.12rem 0}
    .${WARN_CLASS} .snap-hint{margin:.45rem 0;padding:.45rem .65rem;border-radius:.4rem;font-size:.9em;
      background:color-mix(in srgb, var(--color-primary,#3b82f6) 8%, var(--color-base-100,#fff));
      border:1px solid color-mix(in srgb, var(--color-primary,#3b82f6) 24%, transparent)}
    .${WARN_CLASS} .snap-hint strong{font-weight:700}
    .${WARN_CLASS} .snap-loc-link{cursor:pointer;text-decoration:underline dotted;color:color-mix(in srgb, var(--color-primary,#3b82f6) 70%, var(--color-base-content,#1f2937))}
    .${WARN_CLASS} .snap-row{display:flex;gap:.5rem;align-items:center;flex-wrap:wrap;margin-top:.55rem}
    .${WARN_CLASS} .snap-btn{cursor:pointer;border-radius:.4rem;padding:.28rem .72rem;font-size:.88em;font-weight:600;
      border:1px solid color-mix(in srgb, var(--color-base-content,#1f2937) 25%, transparent);
      background:var(--color-base-100,#fff);color:var(--color-base-content,#1f2937)}
    .${WARN_CLASS} .snap-btn:hover{background:var(--color-base-200,#f4f4f5)}
    .${WARN_CLASS} details{margin-top:.5rem}
    .${WARN_CLASS} summary{cursor:pointer;font-size:.88em;opacity:.8}
    .${WARN_CLASS} pre{font-size:.78em;white-space:pre-wrap;overflow-x:auto;opacity:.9;margin:.35rem 0 0}`
    const BOND_CSS = `
    bond.${DISABLED_BOND_CLASS}{opacity:.72;pointer-events:none;user-select:none}
    bond.${DISABLED_BOND_CLASS} input,
    bond.${DISABLED_BOND_CLASS} select,
    bond.${DISABLED_BOND_CLASS} textarea,
    bond.${DISABLED_BOND_CLASS} button{cursor:not-allowed}
    .pss-island-fallback-bond-status{display:inline-block;
      margin-left:.55rem;padding:.12rem .45rem;border-radius:999px;font-size:.72rem;font-weight:700;
      letter-spacing:.02em;color:var(--color-base-content,#1f2937);
      background:color-mix(in srgb,var(--color-warning,#f59e0b) 14%,var(--color-base-100,#fff));
      border:1px solid color-mix(in srgb,var(--color-warning,#f59e0b) 38%,transparent)}`
    const ensure_card_css = () => {
        if (document.getElementById("snapshot-card-css")) return
        const st = document.createElement("style")
        st.id = "snapshot-card-css"
        st.textContent = CARD_CSS + BOND_CSS
        document.head.append(st)
    }

    // Strip sandbox-module gensyms and internal wrapper names from diagnostic text.
    const clean_diag_text = (s) =>
        (s ?? "")
            .replace(/(?:Main\.)?var"##(?:Snapshot|PlutoIsland)Compile#\d+"\./g, "")
            .replace(/\b_snap_(?:probe|cell)_\d+\b/g, "<cell>")

    const is_anon_func_name = (fn) => {
        if (!fn) return true
        const s = String(fn).trim()
        return !s || s === "<cell>" || /^(?:\(::)?(?:var")?#\d+(?:#\d+)?(?:"|\))?\)?$/.test(s) || /^_snap_(?:probe|cell|init)_\d*$/.test(s)
    }

    const KIND_TITLE = {
        unsupported_method: "Unsupported method call",
        unsupported_intrinsic: "Unsupported intrinsic",
        unsupported_type: "Unsupported type",
        value_stub: "Unsupported value operation",
        ir_node: "Unsupported IR construct",
        validation: "WebAssembly validation failure",
        runtime: "Browser runtime error",
        outside_subset: "Outside Julia's static trim subset",
        rejectionerror: "WasmTarget subset rejection",
        unresolved_call: "Dynamic dispatch (unresolved call)",
        unresolved_invoke: "Dynamic method invocation",
        unresolved_builtin_call: "Unresolved built-in call",
        unresolved_function_call: "Unresolved function call",
        unresolved_call_argument: "Abstractly typed call argument",
        runtime_ccall: "Runtime C call (ccall)",
        unported: "Unported compiler construct",
        unquarantined: "Unimplemented compiler construct",
        programerror: "Module export or configuration error",
        invalidmodule: "Invalid WebAssembly module",
        internal: "Internal compiler error",
    }

    const format_origin_label = (d, cell_id) => {
        if (d?.origin_label) return d.origin_label
        if (d?.cell) {
            const prefix = d.cell === cell_id ? "Local" : "Other"
            return d.line ? `${prefix}: line ${d.line}` : prefix
        }
        return d?.loc ? clean_diag_text(d.loc) : null
    }

    // scroll-to + flash the offending cell (lean export mount or classic Pluto DOM)
    const jump_to_cell = (id) => {
        const el = find_mount(id)
                || find_pluto_cell(id)
        if (!el) return
        el.scrollIntoView({ behavior: "smooth", block: "center" })
        el.animate([{ outline: "3px solid var(--color-warning,#f59e0b)", outlineOffset: "4px" },
                    { outline: "3px solid transparent", outlineOffset: "4px" }],
                   { duration: 1800, easing: "ease-out" })
    }

    const annotate_code_with_line = (code, active_line) => {
        if (!code) return ""
        const rows = String(code).replace(/\r\n/g, "\n").split("\n")
        return rows.map((txt, idx) => {
            const ln = idx + 1
            const marker = active_line && ln === active_line ? ">>>" : "   "
            return `${marker} ${String(ln).padStart(3, " ")} | ${txt}`
        }).join("\n")
    }

    // Copy-pasteable AI/bug-report context block modeled on Pluto's Ask AI payload
    const ai_context = (cell, group) => {
        const d = cell.diag ?? {}
        const bonds = (group.bonds ?? []).map((b, i) =>
            `@bind ${b}${group.arg_types?.[i] ? "::" + group.arg_types[i] : ""}`).join(" · ")
        const fn = is_anon_func_name(d.func) ? null : clean_diag_text(d.func)
        const origin = format_origin_label(d, cell.id)
        const is_other = Boolean(d.cell && d.cell !== cell.id)
        const lines = [
            "<snapshot-wasm-failure-context>",
            "This is from a Pluto.jl notebook exported with Snapshot.jl. A reactive cell",
            "that depends on @bind inputs failed to compile to WebAssembly via WasmTarget.jl,",
            "so it remains static in this export.",
            "",
            `Bound inputs: ${bonds || "(unknown)"}`,
            `Root cause: ${KIND_TITLE[d.kind] ?? d.kind ?? "unknown"}` +
                (fn ? ` in \`${fn}\`` : " in this cell") +
                (origin ? ` (${origin})` : ""),
        ]
        if (d.construct) {
            lines.push(`Compiler statement: ${clean_diag_text(d.construct)}`)
        }
        if (d.hint) {
            lines.push(`Suggested fix direction: ${d.hint}`)
        }
        lines.push("")

        const chain = Array.isArray(d.call_chain) && d.call_chain.length
            ? d.call_chain
            : (Array.isArray(d.stack) ? d.stack : [])
        if (chain.length) {
            lines.push("Call chain (origin first):")
            chain.forEach((fr, idx) => {
                const fname = is_anon_func_name(fr.func) ? "this cell" : clean_diag_text(fr.sig || fr.func)
                const loc = fr.cell_label || fr.loc || "unknown"
                lines.push(`  [${idx + 1}] ${fname} @ ${loc}`)
            })
            lines.push("")
        }

        if (Array.isArray(d.provenance) && d.provenance.length) {
            lines.push("Type provenance:")
            for (const p of d.provenance) lines.push(`  - ${clean_diag_text(p)}`)
            lines.push("")
        }

        if (cell.offending_code) {
            lines.push(
                `Originating helper cell (${origin || "Other cell"}):`,
                "```julia",
                annotate_code_with_line(cell.offending_code, cell.offending_line ?? d.line),
                "```",
                "",
            )
        }
        if (cell.code) {
            lines.push(
                is_other ? "Affected reactive cell:" : `Affected cell (${origin || "Local"}):`,
                "```julia",
                is_other ? cell.code : annotate_code_with_line(cell.code, cell.offending_line ?? d.line),
                "```",
                "",
            )
        }
        if (d.ledger && d.ledger.length > 1) {
            lines.push("Full compiler ledger:")
            for (const l of d.ledger) {
                const lfn = is_anon_func_name(l.func) ? "<cell>" : clean_diag_text(l.func)
                const casc = l.cascading ? " (cascading)" : ""
                lines.push(`  [#${l.index ?? "?"}${casc}] [${l.kind}] in \`${lfn}\`${l.loc ? " at " + clean_diag_text(l.loc) : ""}: ${clean_diag_text(l.construct)}`)
                if (Array.isArray(l.provenance)) {
                    for (const p of l.provenance) lines.push(`      provenance: ${clean_diag_text(p)}`)
                }
            }
            lines.push("")
        }
        if (!d.construct) lines.push("Raw failure reasons:", ...(cell.reasons ?? []), "")
        lines.push(
            "WasmTarget compiles Julia's static trim subset (juliac --trim=safe) to WasmGC.",
            "When suggesting fixes: keep each cell as its own code block, preserve global",
            "variable names, and make the flagged helper or cell concretely type-stable",
            "(avoid Any[] containers, keep variable types concrete across branches/loops).",
            "</snapshot-wasm-failure-context>")
        return lines.join("\n")
    }

    const warning_node = (cell, group) => {
        ensure_card_css()
        const wrap = document.createElement("div")
        wrap.className = "markdown " + WARN_CLASS
        const card = document.createElement("div")
        card.className = "snap-card"

        const d = cell?.diag
        const fn = d && !is_anon_func_name(d.func) ? clean_diag_text(d.func) : null
        const origin = format_origin_label(d, cell?.id)
        const is_other = Boolean(d?.cell && d.cell !== cell?.id)

        // Header bar: status title + Pluto-style origin pill ("grab_bag_total · Other: line 5")
        const head = document.createElement("div")
        head.className = "snap-card-head"
        const title = document.createElement("p")
        title.className = "snap-card-title"
        title.textContent = "⚡ Not interactive in this export"
        head.append(title)

        if (origin) {
            const badge = document.createElement(is_other ? "button" : "span")
            if (is_other) badge.type = "button"
            badge.className = "snap-origin-badge" + (is_other ? " is-link" : "")
            badge.textContent = fn ? `${fn} · ${origin}` : origin
            if (is_other) {
                badge.title = "Jump to the originating cell"
                badge.onclick = () => jump_to_cell(d.cell)
            }
            head.append(badge)
        }
        card.append(head)

        // Bound inputs as chips
        if (group?.bonds?.length) {
            const p = document.createElement("p")
            p.className = "snap-meta"
            p.append("Bound inputs: ")
            group.bonds.forEach((b, i) => {
                const chip = document.createElement("span")
                chip.className = "snap-chip"
                chip.textContent = "@bind " + b + (group.arg_types?.[i] ? "::" + group.arg_types[i] : "")
                p.append(chip)
            })
            card.append(p)
        }

        if (d && d.construct) {
            // 1. Human-readable root cause headline (never leaks anonymous `#2`)
            const headline = document.createElement("p")
            headline.className = "snap-headline"
            const kindTitle = KIND_TITLE[d.kind] ?? d.kind ?? "Compilation rejected"
            headline.append(kindTitle)
            if (fn) {
                headline.append(" in ")
                const codeEl = document.createElement("code")
                codeEl.textContent = fn
                headline.append(codeEl)
            } else {
                headline.append(" in this cell")
            }
            card.append(headline)

            // 2. Exact compiler statement
            const why = document.createElement("div")
            why.className = "snap-why"
            why.textContent = clean_diag_text(d.construct)
            card.append(why)

            // 3. Pluto-style inline LinePreview of the originating cell (`±2` lines)
            const ctx_lines = Array.isArray(cell?.context_lines) ? cell.context_lines : []
            if (ctx_lines.length > 0) {
                const preview = document.createElement("div")
                preview.className = "snap-preview" + (is_other ? " is-clickable" : "")
                if (is_other) {
                    preview.title = "Click to jump to this cell"
                    preview.onclick = () => jump_to_cell(d.cell)
                }
                const bar = document.createElement("div")
                bar.className = "snap-preview-bar"
                const locSpan = document.createElement("span")
                locSpan.textContent = is_other
                    ? `Originating cell (${origin || "Other cell"})`
                    : `In this cell (${origin || "Local"})`
                bar.append(locSpan)
                if (is_other) {
                    const jumpSpan = document.createElement("span")
                    jumpSpan.className = "snap-preview-jump"
                    jumpSpan.textContent = "Jump to cell →"
                    bar.append(jumpSpan)
                }
                preview.append(bar)

                const linesBox = document.createElement("div")
                linesBox.className = "snap-preview-lines"
                for (const row of ctx_lines) {
                    const r = document.createElement("div")
                    r.className = "snap-preview-row" + (row.active ? " is-active" : "")
                    const ln = document.createElement("span")
                    ln.className = "snap-preview-ln"
                    ln.textContent = String(row.line ?? "")
                    const txt = document.createElement("span")
                    txt.textContent = row.text ?? ""
                    r.append(ln, txt)
                    linesBox.append(r)
                }
                preview.append(linesBox)
                card.append(preview)
            } else if (is_other) {
                const p = document.createElement("p")
                const a = document.createElement("span")
                a.className = "snap-loc-link"
                a.textContent = "The failure originates in another cell. Click to jump there."
                a.onclick = () => jump_to_cell(d.cell)
                p.append(a)
                card.append(p)
            }

            // 4. Clean Pluto-style call chain (user frames prioritized; Base/stdlib collapsed)
            const chain = Array.isArray(d.call_chain) ? d.call_chain : []
            if (chain.length > 0) {
                const userFrames = chain.filter((fr) => fr.is_user_cell || !fr.is_stdlib)
                const shown = userFrames.length > 0 ? userFrames : chain.slice(0, 3)
                const hiddenStdlib = chain.length - shown.length

                const lbl = document.createElement("div")
                lbl.className = "snap-section-label"
                lbl.textContent = "Call stack"
                card.append(lbl)

                const ul = document.createElement("ul")
                ul.className = "snap-stack"
                shown.forEach((fr, idx) => {
                    const li = document.createElement("li")
                    const num = document.createElement("span")
                    num.className = "snap-stack-idx"
                    num.textContent = `[${idx + 1}]`
                    const fnEl = document.createElement("span")
                    fnEl.className = "snap-stack-fn"
                    fnEl.textContent = is_anon_func_name(fr.func)
                        ? "this cell"
                        : clean_diag_text(fr.sig || fr.func)
                    li.append(num, fnEl)

                    const flabel = fr.cell_label || (fr.loc ? clean_diag_text(fr.loc) : null)
                    if (flabel) {
                        const frOther = Boolean(fr.cell && fr.cell !== cell?.id)
                        const locEl = document.createElement("span")
                        locEl.className = "snap-stack-loc" + (frOther ? " is-link" : "")
                        locEl.textContent = `@ ${flabel}`
                        if (frOther) {
                            locEl.title = "Jump to this cell"
                            locEl.onclick = () => jump_to_cell(fr.cell)
                        }
                        li.append(locEl)
                    }
                    ul.append(li)
                })
                if (hiddenStdlib > 0) {
                    const li = document.createElement("li")
                    li.style.opacity = "0.65"
                    li.textContent = `+ ${hiddenStdlib} Base/stdlib frame${hiddenStdlib === 1 ? "" : "s"} (see compiler details)`
                    ul.append(li)
                }
                card.append(ul)
            }

            // 5. Type provenance from TrimVerifier (if present)
            const prov = Array.isArray(d.provenance) ? d.provenance : []
            if (prov.length > 0) {
                const lbl = document.createElement("div")
                lbl.className = "snap-section-label"
                lbl.textContent = "Type provenance"
                card.append(lbl)
                const ul = document.createElement("ul")
                ul.className = "snap-prov"
                for (const item of prov.slice(0, 4)) {
                    const li = document.createElement("li")
                    li.textContent = clean_diag_text(item)
                    ul.append(li)
                }
                card.append(ul)
            }

            // 6. Actionable fix hint
            if (d.hint) {
                const hintBox = document.createElement("div")
                hintBox.className = "snap-hint"
                const strong = document.createElement("strong")
                strong.textContent = "How to fix: "
                hintBox.append(strong, d.hint)
                card.append(hintBox)
            }
        } else {
            const body = document.createElement("p")
            body.textContent =
                "This cell depends on a @bind input, but it could not be compiled " +
                "to WebAssembly, so it will not update when you move the control."
            card.append(body)
        }

        // Actions: Copy AI context + Jump to offending cell
        const row = document.createElement("div")
        row.className = "snap-row"
        const copy = document.createElement("button")
        copy.type = "button"
        copy.className = "snap-btn"
        copy.textContent = "Copy AI context"
        copy.onclick = async () => {
            try {
                await navigator.clipboard.writeText(ai_context(cell ?? {}, group ?? {}))
                copy.textContent = "Copied ✓"
                setTimeout(() => (copy.textContent = "Copy AI context"), 1600)
            } catch { copy.textContent = "Copy failed" }
        }
        row.append(copy)

        if (is_other) {
            const jumpBtn = document.createElement("button")
            jumpBtn.type = "button"
            jumpBtn.className = "snap-btn"
            jumpBtn.textContent = fn ? `Jump to ${fn}` : "Jump to offending cell"
            jumpBtn.onclick = () => jump_to_cell(d.cell)
            row.append(jumpBtn)
        }
        card.append(row)

        const reasons = cell?.reasons ?? []
        const ledger = d?.ledger ?? []
        if (reasons.length > 0 || ledger.length > 0) {
            const det = document.createElement("details")
            const sum = document.createElement("summary")
            sum.textContent = ledger.length > 1
                ? `Compiler details (${ledger.length} diagnostics)`
                : "Compiler details"
            const pre = document.createElement("pre")
            pre.textContent = [
                ...ledger.map((l) => {
                    const lfn = is_anon_func_name(l.func) ? "<cell>" : clean_diag_text(l.func)
                    const casc = l.cascading ? " (cascading)" : ""
                    const hdr = `[#${l.index ?? "?"}${casc}] [${l.kind}] in ${lfn}${l.loc ? " at " + clean_diag_text(l.loc) : ""}: ${clean_diag_text(l.construct)}`
                    const pLines = Array.isArray(l.provenance) && l.provenance.length
                        ? "\n" + l.provenance.map((p) => "    " + clean_diag_text(p)).join("\n")
                        : ""
                    return hdr + pLines
                }),
                ...(ledger.length && reasons.length ? ["", "--- Raw compiler output ---"] : []),
                ...reasons,
            ].join("\n")
            det.append(sum, pre)
            card.append(det)
        }

        wrap.append(card)
        return wrap
    }

    const decorate = async () => {
        const m = await load_manifest()
        if (!m.fallback_warnings) return
        // Detailed reports are optional production review artifacts. The
        // manifest carries a privacy-safe bond-only fallback index so static
        // controls remain honest when report.json is deliberately not shipped.
        const report = (await load_report()) ?? m.fallback_groups ?? []
        if (!report.length) return
        for (const group of report) {
            // A fully-fallback group has no browser recomputation path. Leaving
            // its widgets enabled is deceptive: the native Pluto control moves,
            // but every dependent output stays frozen at export time. Disable
            // the complete group while keeping partial groups usable for the
            // cells that did compile.
            if (group.judgement === "fallback") {
                ensure_card_css()
                for (const name of group.bonds ?? []) {
                    for (const bond of root.querySelectorAll("bond[def]")) {
                        if (bond.getAttribute("def") !== name) continue
                        const statusId = `pss-fallback-bond-${group.id ?? "group"}-${name}`
                        bond.classList.add(DISABLED_BOND_CLASS)
                        bond.inert = true
                        bond.setAttribute("aria-disabled", "true")
                        bond.setAttribute("aria-describedby", statusId)
                        for (const control of bond.querySelectorAll("input,select,textarea,button")) {
                            control.disabled = true
                            control.setAttribute("aria-disabled", "true")
                            control.setAttribute("aria-describedby", statusId)
                        }
                        if (!root.querySelector(`[id="${statusId}"]`)) {
                            const status = document.createElement("span")
                            status.id = statusId
                            status.className = "pss-island-fallback-bond-status"
                            status.setAttribute("role", "status")
                            // The bond itself is inert and therefore absent from
                            // the accessibility tree. This sibling is its complete
                            // accessible replacement; identify the Julia binding
                            // without echoing a possibly-sensitive input value.
                            const configured = group.fallback_kind === "configured"
                            const statusText = configured
                                ? `@bind ${name} — static in this published export (configured by the publisher)`
                                : `@bind ${name} — static in this export`
                            status.setAttribute("aria-label", statusText)
                            status.textContent = statusText
                            bond.after(status)
                        }
                    }
                }
            }
            for (const cell of group.cells ?? []) {
                if (cell.ok) continue
                // lean export mount (#out-<id>) first, classic Pluto DOM as fallback —
                // without this the compile-time fallback warning never showed in the
                // lean therapy export (the duo / combine()-widget cell looked plain).
                const host = find_mount(cell.id)
                          || find_pluto_cell_output(cell.id)
                if (!host || host.querySelector(`.${WARN_CLASS}`)) continue
                host.prepend(warning_node(cell, group))
            }
        }
    }

    let report_promise = null
    const load_report = () => {
        if (!report_promise) {
            report_promise = (embedded_assets
                ? Promise.resolve(embedded_assets.files?.["report.json"] !== undefined
                    ? embedded_json("report.json") : null)
                : orig_fetch(new URL("report.json", assets_base))
                    .then((r) => {
                        if (r.status === 404) return null
                        if (!r.ok) throw new Error(`HTTP ${r.status}`)
                        return r.json()
                    }))
                .catch(() => {
                    report_promise = null
                    return null
                })
        }
        return report_promise
    }

    // decorate once the editor has rendered cells, and keep decorations alive
    // across re-renders (idempotent — settles after one observer round-trip)
    let decorate_scheduled = null
    const schedule_decorate = () => {
        clearTimeout(decorate_scheduled)
        decorate_scheduled = setTimeout(() => decorate().catch(() => {}), 400)
    }
    const decorate_observer = new MutationObserver(schedule_decorate)
    decorate_observer.observe(root === document ? document.documentElement : root, { childList: true, subtree: true })
    schedule_decorate()

    runtime.dispose = () => {
        if (runtime.disposed) return
        runtime.disposed = true
        decorate_observer.disconnect()
        lazy_observer?.disconnect()
        lazy_observer = null
        clearTimeout(decorate_scheduled)
        if (lean_raf_id !== null) {
            cancelAnimationFrame(lean_raf_id)
            lean_raf_id = null
        }
        uninstall_fetch?.()
        uninstall_fetch = null
        if (root !== document && root.__pi_renderAll === render_all) delete root.__pi_renderAll
        if (window.__pi_renderAll === render_all) delete window.__pi_renderAll
        lean_waiters.splice(0).forEach((w) => w.resolve())
        if (runtimes.get(root) === runtime) runtimes.delete(root)
        if (window.__snapshotIslandRuntime === runtime) delete window.__snapshotIslandRuntime
    }
    window.addEventListener("therapy:router:before-swap", runtime.dispose, { once: true })

    console.log(needs_fetch_hook
        ? "🏝️ wasm islands shim installed (fetch interception active)"
        : "🏝️ wasm islands shim installed (lean runtime active)")
})()
