# Snapshot test suite — extraction, compilation, oracle, judgement, and
# (when node is available) the full export. One process, one warmup.

using Test
import Base64
import Pluto
import JSON
import Pkg
using Snapshot

const HAS_NODE = Sys.which("node") !== nothing

@testset "registry package contract" begin
    root = dirname(@__DIR__)
    project = Pkg.TOML.parsefile(joinpath(root, "Project.toml"))
    docs_project = Pkg.TOML.parsefile(joinpath(root, "docs", "Project.toml"))
    @test !haskey(project, "sources")
    @test project["compat"]["WasmTarget"] == "0.7.1 - 0.99, 1"
    @test project["compat"]["NodeJS_24_jll"] == "24"
    @test !haskey(docs_project, "sources")
    @test docs_project["compat"]["Therapy"] == "0.4 - 0.99, 1"
    @test docs_project["compat"]["WasmTarget"] == "0.7.1 - 0.99, 1"

    verifier = Snapshot._verifier_node()
    @test !occursin("experimental-wasm", string(verifier))
    @test startswith(strip(read(`$verifier --version`, String)), "v24.")
end

@testset "future-proof WasmTarget backend & BinaryPlatforms contract" begin
    # JuliaLang/julia#64675 BinaryPlatforms triplet conventions
    p_gc = WasmPlatformSpec()
    @test wasm_platform_triplet(p_gc) == "wasm32-unknown-unknown-gc"
    p_wasi_gc = WasmPlatformSpec(; os="wasi", os_version=v"2", call_abi="gc")
    @test wasm_platform_triplet(p_wasi_gc) == "wasm32-unknown-wasip2-gc"
    p_wasi_lin = WasmPlatformSpec(; os="wasi", os_version=v"1", call_abi="linear")
    @test wasm_platform_triplet(p_wasi_lin) == "wasm32-unknown-wasip1"
    p_em = WasmPlatformSpec(; os="emscripten", call_abi="linear")
    @test wasm_platform_triplet(p_em) == "wasm32-unknown-emscripten"

    meta = WasmTargetMeta(; host_modules=["snapshot_io", "canvas2d"])
    d = Snapshot.target_meta_dict(meta)
    @test d["triplet"] == "wasm32-unknown-unknown-gc"
    @test d["call_abi"] == "gc"
    @test d["host_modules"] == ["snapshot_io", "canvas2d"]
    @test d["linked_modules"] == Any[]
    @test d["compiler"] == "WasmTarget.jl"

    # Isolation invariant: compile.jl and extract.jl never touch WasmTarget internals
    root = dirname(@__DIR__)
    compiler_source = read(joinpath(root, "src", "compile.jl"), String)
    extract_source = read(joinpath(root, "src", "extract.jl"), String)
    backend_source = read(joinpath(root, "src", "wasm_backend.jl"), String)
    @test occursin("compile_wasm_entry(", compiler_source)
    @test !occursin("WasmTarget.compile_multi", compiler_source)
    @test !occursin("WasmTarget.WasmModule", compiler_source)
    @test !occursin("WasmTarget.Bridge", compiler_source)
    @test !occursin("WasmTarget.Bridge", extract_source)
    @test !occursin("WasmTarget.compile_module(", compiler_source)
    @test !occursin("WasmTarget.to_bytes(", compiler_source)
    @test !occursin("WasmTarget.optimize(", compiler_source)
    @test occursin("pushfirst!(LOAD_PATH, env_dir)", compiler_source)
    @test !occursin("Pkg.activate", compiler_source)
    @test occursin("WasmTarget.compile", backend_source)
end

@testset "content-addressed export cache" begin
    fp = snapshot_engine_fingerprint()
    @test length(fp) == 64
    @test fp == snapshot_engine_fingerprint()

    nb = joinpath(@__DIR__, "notebooks", "demo.jl")
    k1 = notebook_export_cache_key(nb; therapy=true, single_file=false)
    k2 = notebook_export_cache_key(nb; therapy=true, single_file=true)
    k3 = notebook_export_cache_key(nb; therapy=true, optimize=:speed)
    @test k1 != k2
    @test k1 != k3
    @test k1 == notebook_export_cache_key(nb; therapy=true, single_file=false)
    @test k1 == notebook_export_cache_key(nb; therapy=true, single_file=false, optimize=:size)
end

@testset "fun export theme contract" begin
    root = dirname(@__DIR__)
    themes = read(joinpath(root, "assets", "classic-themes.css"), String)
    exporter = read(joinpath(root, "src", "exporter.jl"), String)
    docs_exporter = read(joinpath(root, "docs", "export_notebooks.jl"), String)
    @test occursin(":root[data-theme=\"fun-light\"]", themes)
    @test occursin(":root[data-theme=\"fun-dark\"]", themes)
    @test occursin("fun-light", exporter)
    @test occursin("<option value=\"fun-light\">", exporter)
    @test occursin("<option value=\"fun-dark\">", exporter)
    @test occursin("function scrollHeading(h, behavior)", exporter)
    @test occursin("h.closest && h.closest(\".sn-main\")", exporter)
    @test occursin("scroller.scrollTo", exporter)
    @test occursin("hr.top - sr.top - inset", exporter)
    @test occursin("if (shell) shell.scrollTop = 0", exporter)
    @test occursin("var pendingHash", exporter)
    @test occursin("restoreCollectionHash", exporter)
    @test occursin("window.addEventListener(\"hashchange\"", exporter)
    @test occursin("prefers-reduced-motion: reduce", exporter)
    @test occursin("--snapshot-toc-top", exporter)
    @test occursin("--snapshot-toc-max-height", exporter)
    @test occursin("daisyui@5.6.2/themes.css", exporter)
    @test occursin("@plutojl/lezer-julia@1.2.0", exporter)
    @test occursin("@lezer/highlight@1.2.3", exporter)
    @test occursin("@lezer/common@1.5.2", exporter)
    @test occursin("@codemirror/lang-html@6.4.11", exporter)
    @test occursin("tag === \"HTML\" || tag === \"Base.HTML\"", exporter)
    @test occursin("containsEmbeddedHtml(juliaTree, code) ? (await loadMixedParser()).parse(code)", exporter)
    @test !occursin("daisyui@5/themes.css", exporter)
    @test occursin("snapshot_engine_fingerprint", docs_exporter)
    @test occursin("shared_fonts_path", docs_exporter)
end

@testset "generated Pluto styling is current and token-driven" begin
    committed = read(joinpath(dirname(@__DIR__), "assets", "pluto-output.css"), String)
    @test committed == Snapshot.PLUTO_OUTPUT_CSS
    @test occursin("--snapshot-syntax-keyword", committed)
    @test occursin("var(--snapshot-syntax-keyword)", committed)
    @test !occursin("#00000010", committed)
    @test !occursin("rgba(0, 0, 0, 0.05)", committed)
end

@testset "featured notebook coverage gate" begin
    root = dirname(@__DIR__)
    verifier = joinpath(root, "docs", "verify_notebook_coverage.jl")
    @test isfile(verifier)
    @test success(`$(Base.julia_cmd()) --startup-file=no $verifier $(joinpath(root, "docs", "notebooks-static", "index.json"))`)
    exporter = read(joinpath(root, "src", "exporter.jl"), String)
    docs_exporter = read(joinpath(root, "docs", "export_notebooks.jl"), String)
    @test occursin("snapshot_engine_fingerprint", docs_exporter)
    @test occursin("export_cache_hash(src)", docs_exporter)
    @test occursin("t === \"button\"", exporter)
    @test occursin("findHolder(b)", exporter)
    @test occursin("queueMicrotask", exporter)
    # Lean pages must preserve Pluto's inline-widget execution scope and marshal
    # a combine() bond's multiple child inputs as one ordered value.
    @test occursin("const __run=async function()", exporter)
    @test occursin("const Generators=window.Generators", exporter)
    @test occursin("holder && !holderIsInput && holder.value !== undefined", exporter)
    @test occursin("inp.type !== \"submit\" && inp.type !== \"reset\"", exporter)
    @test occursin("fields.map(fieldValue)", exporter)
    @test occursin("addEventListener(\"input\"", exporter)
    @test occursin("capture: true, signal: lifecycle.signal", exporter)
end

const DEMO = joinpath(@__DIR__, "notebooks", "demo.jl")          # slider → x^2 → md
const TWO_GROUPS = joinpath(@__DIR__, "notebooks", "two_groups.jl")  # island group + fallback group
const ERROR_OUTPUT = joinpath(@__DIR__, "notebooks", "error_output.jl")
const TOC_SCROLL = joinpath(@__DIR__, "notebooks", "toc_scroll.jl")
const RAW_CONTROLS = joinpath(@__DIR__, "notebooks", "raw_controls.jl")

@testset "file protocol guidance is interactive-only and idempotent" begin
    source = "<!doctype html><html><head><title>x</title></head><body></body></html>"
    injected = inject_islands_script(source, "x.islands")
    reinjected = inject_islands_script(injected, "x.islands")

    @test count("<script id=\"snapshot-file-protocol-warning\">", injected) == 1
    @test count("x.islands/shim.js", injected) == 1
    @test reinjected == injected
    @test occursin("window.location.protocol !== \"file:\"", injected)
    @test occursin("single_file=true", injected)
    @test !occursin("snapshot-file-protocol-warning", source)
end

@testset "portable asset registry is path- and script-safe" begin
    @test Snapshot._portable_asset_key("..\\shared fonts\\atlas.json") ==
          "../shared fonts/atlas.json"
    hostile = "</script><script>window.pwned=true</script>"
    bootstrap = Snapshot._embedded_assets_bootstrap(Dict(hostile => "AA=="))
    @test !occursin(hostile, bootstrap)
    @test count("</script>", bootstrap) == 1
    @test occursin("type=\"application/json\"", bootstrap)
    @test occursin("id=\"snapshot-embedded-assets\"", bootstrap)
end

session = Pluto.ServerSession()
session.options.evaluation.workspace_use_distributed = false

@testset "lean error output is concise" begin
    errored = Pluto.SessionActions.open(session, ERROR_OUTPUT; run_async=false)
    error_out = mktempdir()
    html = Snapshot.generate_therapy_html(errored, error_out, "error_output", nothing)
    write(joinpath(error_out, "error_output.html"), html)
    @test occursin("Notebook cell failed", html)
    @test occursin("<jlerror class=\"snapshot-error\">", html)
    @test occursin("<div class=\"error-header\"><secret-h1>Notebook cell failed</secret-h1></div>", html)
    @test occursin("<header translate=\"no\"><p>", html)
    @test !occursin("<jlerror><header>Notebook cell failed</header><pre>", html)
    @test occursin("short public message", html)
    @test occursin("&lt;script&gt;alert(1)&lt;/script&gt;&amp;", html)
    @test !occursin("<script>alert(1)</script>", html)
    @test !occursin(":stacktrace", lowercase(html))
    @test !occursin("Base_compiler.jl", html)
    @test !occursin("error_output.jl#", html)
    if HAS_NODE
        error_e2e = joinpath(@__DIR__, "e2e_error_theme.mjs")
        error_proc = run(ignorestatus(`node $error_e2e $error_out`))
        if error_proc.exitcode == 2
            @test_skip "playwright unavailable"
        else
            @test error_proc.exitcode == 0
        end
    end
    Pluto.SessionActions.shutdown(session, errored; async=false)
end

@testset "raw HTML controls preserve affordance" begin
    notebook = Pluto.SessionActions.open(session, RAW_CONTROLS; run_async=false)
    out = mktempdir()
    html = Snapshot.generate_therapy_html(notebook, out, "raw_controls", nothing)
    write(joinpath(out, "raw_controls.html"), html)
    @test occursin("data-mime=\"text/html\"", html)
    @test occursin("data-snapshot-unstyled", html)
    @test occursin("cursor:pointer", html)
    if HAS_NODE
        proc = run(ignorestatus(`node $(joinpath(@__DIR__, "e2e_raw_controls.mjs")) $out`))
        proc.exitcode == 2 ? (@test_skip "playwright unavailable") : (@test proc.exitcode == 0)
    end
    Pluto.SessionActions.shutdown(session, notebook; async=false)
end

@testset "import binding syntax" begin
    parsed_import = Snapshot._parse_cell(Pluto.Cell("""import Base as B
    # An ordinary trailing comment is still part of a valid Pluto cell.
    """))
    @test parsed_import isa Expr
    @test parsed_import.head === :toplevel
    @test Snapshot._parse_cell(Pluto.Cell("x = 1\ny = x + 1")) isa Expr
    @test Snapshot._parse_cell(Pluto.Cell("x =")) === nothing

    explicit_names(src) = Snapshot._import_names(session, nothing, Meta.parse(src))
    @test explicit_names("using Foo: x, y") == Set([:x, :y])
    @test explicit_names("import Foo: x") == Set([:x])
    @test explicit_names("import Foo: x as renamed") == Set([:renamed])
    @test explicit_names("using Foo: @widget") == Set([Symbol("@widget")])
    @test explicit_names("import Base: +") == Set([:+])
    @test explicit_names("using .Local: helper") == Set([:helper])
    @test explicit_names("import Foo.Bar") == Set([:Bar])
    @test explicit_names("import Foo as Alias") == Set([:Alias])

    unresolved = Set([:needed])
    successful_unknown = (names=Set{Symbol}(), direct_names=Set{Symbol}(),
        module_names=Set([:Foo]), analysis_ok=false,
        cell_succeeded=true, compiler_available=false,
        expr=Meta.parse("using Foo"))
    errored_unknown = (names=Set{Symbol}(), direct_names=Set{Symbol}(),
        module_names=Set([:Foo]), analysis_ok=false,
        cell_succeeded=false, compiler_available=false,
        expr=Meta.parse("using Foo"))
    @test Snapshot._import_relevant(successful_unknown, unresolved)
    @test !Snapshot._import_relevant(errored_unknown, unresolved)
    @test Snapshot._import_relevant(errored_unknown, Set([:Foo]))
    @test !Snapshot._import_relevant(successful_unknown, Set{Symbol}())

    direct_mean = (names=Set([:Statistics, :mean]),
        direct_names=Set([:Statistics, :mean]), module_names=Set([:Statistics]),
        analysis_ok=true, cell_succeeded=true, compiler_available=true,
        expr=Meta.parse("using Statistics"))
    reexported_mean = (names=Set([:PoisonReexport, :mean]),
        direct_names=Set([:PoisonReexport]), module_names=Set([:PoisonReexport]),
        analysis_ok=true, cell_succeeded=true, compiler_available=false,
        expr=Meta.parse("using PoisonReexport"))
    direct_providers = union(direct_mean.direct_names, reexported_mean.direct_names)
    @test Snapshot._import_relevant(direct_mean, Set([:mean]), direct_providers)
    @test !Snapshot._import_relevant(reexported_mean, Set([:mean]), direct_providers)
    @test Snapshot._import_relevant(merge(reexported_mean,
        (compiler_available=true,)), Set([:mean]), direct_providers)
end

# ─── demo notebook: extraction → compile → oracle ───────────────────────────
notebook = Pluto.SessionActions.open(session, DEMO; run_async=false)
original_state = Pluto.notebook_to_js(notebook)
connections = bound_variable_connections_graph(session, notebook)

@testset "embedded fragment inherits host theme" begin
    inline_fragment_html = Snapshot.generate_therapy_html(notebook, mktempdir(),
        "demo", nothing; fragment=true)
    @test occursin("data-snapshot-requires=\"daisyui-themes@5.6.2 katex@0.11.1\"", inline_fragment_html)
    @test occursin("daisyui@5.6.2/themes.css", inline_fragment_html)
    @test occursin("katex@0.11.1/dist/katex.min.css", inline_fragment_html)
    @test occursin("katex@0.11.1/dist/katex.min.js", inline_fragment_html)

    fragment_html = Snapshot.generate_therapy_html(notebook, mktempdir(),
        "demo", nothing; fragment=true, fragment_dependencies=:host)
    @test occursin("class=\"snap-notebook\"", fragment_html)
    @test occursin("data-snapshot-requires=\"daisyui-themes@5.6.2 katex@0.11.1\"", fragment_html)
    @test !occursin("<link rel=\"stylesheet\"", fragment_html)
    @test !occursin("<script defer src=\"https://cdn.jsdelivr.net/npm/katex", fragment_html)
    @test !occursin("localStorage.getItem('snap-theme')", fragment_html)
    @test occursin(":root[data-theme=\"fun-dark\"] .snap-notebook", fragment_html)
    @test occursin(".snap-notebook[data-theme=\"classic-light\"]", fragment_html)
    @test !occursin("__snapshotThemeObserver", fragment_html)
    @test_throws ArgumentError Snapshot.generate_therapy_html(notebook, mktempdir(),
        "demo", nothing; fragment=true, fragment_dependencies=:invalid)
end

@testset "embedded ToC scrolls only the collection pane" begin
    toc_notebook = Pluto.SessionActions.open(session, TOC_SCROLL; run_async=false)
    toc_fragment = Snapshot.generate_therapy_html(toc_notebook, mktempdir(),
        "toc_scroll", nothing; fragment=true)
    @test occursin("class=\"plutoui-toc aside indent toc-embedded\"", toc_fragment)
    @test occursin("ordinary notebook content", toc_fragment)
    @test occursin("h.closest && h.closest(\".sn-main\")", toc_fragment)
    @test occursin("scroller.scrollTo", toc_fragment)
    @test occursin("hr.top - sr.top - inset", toc_fragment)
    @test occursin("if (shell) shell.scrollTop = 0", toc_fragment)
    @test occursin("var pendingHash", toc_fragment)
    @test occursin("restoreCollectionHash", toc_fragment)
    @test occursin("history.replaceState", toc_fragment)
    @test occursin("<script data-therapy-rerun>", toc_fragment)
    @test occursin("import(\"https://esm.sh/@plutojl/lezer-julia", toc_fragment)
    @test occursin("code.pl-jl:not([data-snapshot-highlighted])", toc_fragment)
    @test occursin("therapy:router:before-swap", toc_fragment)
    @test occursin("lifecycle.abort()", toc_fragment)
    @test occursin("mutationObserver.disconnect()", toc_fragment)
    exporter_source = read(joinpath(dirname(@__DIR__), "src", "exporter.jl"), String)
    @test occursin("data-therapy-rerun=\\\"blocking\\\"", exporter_source)
    @test occursin("const invalidation=new Promise(function(resolve){__invalidate=resolve;})", exporter_source)
    @test occursin("root.querySelectorAll(\"bond[def]\")", toc_fragment)
    @test occursin("signal: lifecycle.signal", toc_fragment)
    @test count("data-therapy-rerun", toc_fragment) >= 5
    Pluto.SessionActions.shutdown(session, toc_notebook; async=false)
end

@testset "real PlutoUI TableOfContents export is recognized semantically" begin
    # The featured PlutoUI notebook uses the installed upstream
    # `PlutoUI.TableOfContents()`. Its committed export is a real integration
    # fixture: Snapshot must suppress the captured widget and emit exactly one
    # collection-aware ToC of its own.
    featured_fragment = read(joinpath(dirname(@__DIR__), "docs",
        "notebooks-static", "PlutoUI.jl.fragment.html"), String)
    @test count("<nav class=\"plutoui-toc aside indent toc-embedded\"", featured_fragment) == 1
end

@testset "extraction" begin
    groups = extract_groups(session, notebook; connections, original_state)
    @test length(groups) == 1
    g = groups[1]
    @test g.bond_names == [:x]
    @test g.arg_types == [Int64]
    @test g.initial_values == [1]
    @test length(g.cell_plans) == 2
    @test all(p -> p.ok, g.cell_plans)

    # native check: generated fns reproduce the original bodies
    sandbox = Module(:IslandSandbox)
    for p in g.cell_plans
        f = Core.eval(sandbox, p.fn_expr)
        @test Base.invokelatest(f, g.initial_values...) ==
              original_state["cell_results"][p.cell_id]["output"]["body"]
    end
end

@testset "closure-first import fallback" begin
    poison_path = joinpath(@__DIR__, "notebooks", "import_poison.jl")
    fixture_parent = joinpath(@__DIR__, "fixtures")
    pushfirst!(LOAD_PATH, fixture_parent)
    poison = try
        Pluto.SessionActions.open(session, poison_path; run_async=false)
    finally
        popfirst!(LOAD_PATH)
    end
    # Exact production failure shape: Pluto loaded the unrelated package, but
    # the fresh compiler environment cannot resolve it after LOAD_PATH returns
    # to Snapshot's own environment.
    fresh = Module(:PoisonFreshSandbox)
    @test_throws ArgumentError Core.eval(fresh, :(using SnapshotPoisonFixture))
    poison_state = Pluto.notebook_to_js(poison)
    poison_connections = bound_variable_connections_graph(session, poison)
    poison_group = only(extract_groups(session, poison;
        connections=poison_connections, original_state=poison_state))

    # An unrelated failed package cell must neither enter the island preamble
    # nor turn a healthy slider-dependent cell into a group-level failure.
    @test poison_group.ok
    @test all(p -> p.ok, poison_group.cell_plans)
    @test !any(ex -> occursin("SnapshotPoisonFixture", string(ex)),
               poison_group.preamble)
    poison_island = compile_group(poison_group; verify_node=false)
    @test poison_island.ok
    @test isempty(poison_island.cell_failures)

    poison_out = mktempdir()
    poison_assets = generate_wasm_islands(session, poison, poison_state;
        output_dir=poison_out, url_path="import_poison.jl", verify=false)
    @test poison_assets !== nothing
    poison_report = only(JSON.parsefile(joinpath(
        poison_out, "import_poison.islands", "report.json")))
    @test poison_report["judgement"] == "island"
    @test all(c -> c["ok"], poison_report["cells"])
    poison_coverage = JSON.parsefile(joinpath(
        poison_out, "import_poison.islands", "coverage.json"))
    @test poison_coverage["groups"] == Dict(
        "island" => 1, "partial" => 0, "fallback" => 0, "total" => 1)

    # Publisher-declared native-only controls must bypass extraction and
    # compilation entirely while retaining an honest report + warning shim.
    configured_out = mktempdir()
    configured_assets = generate_wasm_islands(session, poison, poison_state;
        output_dir=configured_out, url_path="import_poison.jl", verify=false,
        force_fallback_bonds=[:x])
    @test configured_assets == "import_poison.islands"
    configured_report = only(JSON.parsefile(joinpath(
        configured_out, configured_assets, "report.json")))
    @test configured_report["judgement"] == "fallback"
    @test configured_report["fallback_kind"] == "configured"
    @test configured_report["oracle_samples"] == 0
    @test all(c -> !c["ok"], configured_report["cells"])
    @test any(r -> occursin("island inference intentionally skipped", r),
              configured_report["reasons"])
    configured_manifest = JSON.parsefile(joinpath(
        configured_out, configured_assets, "islands.json"))
    @test isempty(configured_manifest["groups"])
    @test configured_manifest["fallback_groups"] == [
        Dict("bonds" => ["x"], "judgement" => "fallback",
             "fallback_kind" => "configured")]
    @test occursin("configured by the publisher",
        read(joinpath(configured_out, configured_assets, "shim.js"), String))

    invalid_out = mktempdir()
    @test_throws Snapshot.InvalidFallbackBondSelection generate_wasm_islands(
        session, poison, poison_state;
        output_dir=invalid_out, url_path="import_poison.jl", verify=false,
        force_fallback_bonds=[:renamed_or_missing])
    @test !ispath(joinpath(invalid_out, "import_poison.islands"))
    @test_throws Snapshot.InvalidFallbackBondSelection generate_wasm_islands(
        session, poison, poison_state;
        output_dir=invalid_out, url_path="import_poison.jl", verify=false,
        force_fallback_bonds=[1])
    @test_throws Snapshot.InvalidFallbackBondSelection generate_wasm_islands(
        session, poison, poison_state;
        output_dir=invalid_out, url_path="import_poison.jl", verify=false,
        force_fallback_bonds=42)

    bondless = Pluto.SessionActions.open(session, ERROR_OUTPUT; run_async=false)
    bondless_state = Pluto.notebook_to_js(bondless)
    @test_throws Snapshot.InvalidFallbackBondSelection generate_wasm_islands(
        session, bondless, bondless_state;
        output_dir=invalid_out, url_path="error_output.jl", verify=false,
        force_fallback_bonds=[:removed_last_bond])
    @test_throws Snapshot.InvalidFallbackBondSelection generate_wasm_islands(
        session, bondless, bondless_state;
        output_dir=invalid_out, url_path="error_output.jl", verify=false,
        force_fallback_bonds=42)
    Pluto.SessionActions.shutdown(session, bondless)

    # The same filtered preamble must preserve existing per-cell honesty: an
    # independently unsupported sibling is recorded as a partial island rather
    # than letting the unrelated failed import collapse the whole group.
    bad_plan = Snapshot.CellPlan(; cell_id=Base.UUID("ab000006-0000-4000-8000-000000000006"),
        mime="text/plain", export_name="intentional_failure",
        fn_expr=:(function (x::Int64); SnapshotMissingRuntime(x); end), ok=true)
    partial_group = ExtractedGroup(; bond_names=poison_group.bond_names,
        arg_types=poison_group.arg_types, initial_values=poison_group.initial_values,
        preamble=poison_group.preamble,
        cell_plans=vcat(poison_group.cell_plans, [bad_plan]), ok=true)
    partial_island = compile_group(partial_group; verify_node=false)
    @test partial_island.ok
    @test length(partial_island.cells) == length(poison_island.cells)
    @test length(partial_island.cell_failures) == 1

    partial_src = read(poison_path, String)
    partial_cell = """

    # ╔═╡ ab000006-0000-4000-8000-000000000006
    SnapshotMissingRuntime(x)
    """
    partial_src = replace(partial_src,
        "# ╔═╡ 00000000-0000-0000-0000-000000000001" =>
            partial_cell * "\n# ╔═╡ 00000000-0000-0000-0000-000000000001")
    partial_src = replace(partial_src,
        "# ╠═ab000005-0000-4000-8000-000000000005" =>
            "# ╠═ab000005-0000-4000-8000-000000000005\n# ╠═ab000006-0000-4000-8000-000000000006")
    partial_path = joinpath(mktempdir(), "import_partial.jl")
    write(partial_path, partial_src)
    pushfirst!(LOAD_PATH, fixture_parent)
    partial_nb = try
        Pluto.SessionActions.open(session, partial_path; run_async=false)
    finally
        popfirst!(LOAD_PATH)
    end
    partial_state = Pluto.notebook_to_js(partial_nb)
    partial_out = mktempdir()
    @test generate_wasm_islands(session, partial_nb, partial_state;
        output_dir=partial_out, url_path="import_partial.jl", verify=false) !== nothing
    partial_assets = joinpath(partial_out, "import_partial.islands")
    partial_report = only(JSON.parsefile(joinpath(partial_assets, "report.json")))
    @test partial_report["judgement"] == "partial"
    @test count(c -> c["ok"], partial_report["cells"]) == 1
    @test count(c -> !c["ok"], partial_report["cells"]) == 1
    partial_coverage = JSON.parsefile(joinpath(partial_assets, "coverage.json"))
    @test partial_coverage["groups"]["partial"] == 1
    @test partial_coverage["cells"] ==
          Dict("interactive" => 1, "fallback" => 1, "total" => 2)
    partial_manifest = JSON.parsefile(joinpath(partial_assets, "islands.json"))
    @test sum(length(g["cells"]) for g in partial_manifest["groups"]) == 1
    Pluto.SessionActions.shutdown(session, partial_nb)

    # Conversely, if the unavailable package is genuinely referenced, Snapshot
    # must retain its import and report an honest group fallback—not advertise a
    # false island or silently rewrite the user's Julia semantics.
    required_src = replace(read(poison_path, String), "x + 1" =>
        "SnapshotPoisonFixture.poison_marker(x)")
    required_path = joinpath(mktempdir(), "import_required.jl")
    write(required_path, required_src)
    pushfirst!(LOAD_PATH, fixture_parent)
    required_nb = try
        Pluto.SessionActions.open(session, required_path; run_async=false)
    finally
        popfirst!(LOAD_PATH)
    end
    required_state = Pluto.notebook_to_js(required_nb)
    required_group = only(extract_groups(session, required_nb;
        original_state=required_state))
    @test any(ex -> occursin("SnapshotPoisonFixture", string(ex)),
              required_group.preamble)
    required_island = compile_group(required_group; verify_node=false)
    @test !required_island.ok
    @test any(r -> occursin("preamble eval failed", r), required_island.reasons)
    required_out = mktempdir()
    @test generate_wasm_islands(session, required_nb, required_state;
        output_dir=required_out, url_path="import_required.jl", verify=false) !== nothing
    required_report = only(JSON.parsefile(joinpath(
        required_out, "import_required.islands", "report.json")))
    @test required_report["judgement"] == "fallback"
    @test all(c -> !c["ok"], required_report["cells"])

    # Browser contract: a fully-fallback group is truly inert and has a real,
    # accessible status node; the partial sibling remains operable. Re-running
    # decoration after a DOM mutation must not duplicate the status.
    browser_out = mktempdir()
    cp(joinpath(required_out, "import_required.islands"),
       joinpath(browser_out, "import_required.islands"))
    # Production publishers may omit detailed compiler reports. The manifest's
    # privacy-safe fallback index must still make the control inert.
    rm(joinpath(browser_out, "import_required.islands", "report.json"))
    cp(joinpath(partial_out, "import_partial.islands"),
       joinpath(browser_out, "import_partial.islands"))
    write(joinpath(browser_out, "import_required.html"),
          Snapshot.generate_therapy_html(required_nb, browser_out,
              "import_required", "import_required.islands"))
    write(joinpath(browser_out, "import_partial.html"),
          Snapshot.generate_therapy_html(partial_nb, browser_out,
              "import_partial", "import_partial.islands"))
    fallback_e2e = joinpath(@__DIR__, "e2e_fallback.mjs")
    fallback_proc = run(ignorestatus(`node $fallback_e2e $browser_out`))
    if fallback_proc.exitcode == 2
        @test_skip "playwright unavailable"
    else
        @test fallback_proc.exitcode == 0
    end
    Pluto.SessionActions.shutdown(session, required_nb)
    Pluto.SessionActions.shutdown(session, poison)

    soft_path = joinpath(@__DIR__, "notebooks", "import_softscope.jl")
    soft = Pluto.SessionActions.open(session, soft_path; run_async=false)
    soft_state = Pluto.notebook_to_js(soft)
    soft_connections = bound_variable_connections_graph(session, soft)
    soft_group = only(extract_groups(session, soft;
        connections=soft_connections, original_state=soft_state))

    # Pluto does not associate the exported `mean` binding with a plain
    # using-cell. Snapshot must recover the ordinary package import without
    # requiring users to rewrite it as an explicit import.
    @test soft_group.ok
    @test any(ex -> ex isa Expr && ex.head === :using, soft_group.preamble)
    @test any(ex -> ex isa Expr && ex.head === :import &&
                    occursin("magnitude", string(ex)), soft_group.preamble)
    soft_island = compile_group(soft_group; verify_node=false)
    @test soft_island.ok
    @test isempty(soft_island.cell_failures)
    Pluto.SessionActions.shutdown(session, soft)

    # Independent packages exporting the same name leave the unqualified Pluto
    # binding ambiguous. Neither package may be hoisted merely because it lists
    # that export: a healthy sibling must survive as a partial island.
    ambiguous_path = joinpath(@__DIR__, "notebooks", "import_ambiguous.jl")
    pushfirst!(LOAD_PATH, fixture_parent)
    ambiguous = try
        Pluto.SessionActions.open(session, ambiguous_path; run_async=false)
    finally
        popfirst!(LOAD_PATH)
    end
    ambiguous_state = Pluto.notebook_to_js(ambiguous)
    ambiguous_group = only(extract_groups(session, ambiguous;
        original_state=ambiguous_state))
    @test !any(ex -> occursin("SnapshotGoodClashFixture", string(ex)) ||
                    occursin("SnapshotPoisonFixture", string(ex)),
               ambiguous_group.preamble)
    ambiguous_island = compile_group(ambiguous_group; verify_node=false)
    @test ambiguous_island.ok
    @test length(ambiguous_island.cells) == 1
    @test length(ambiguous_island.cell_failures) == 1
    Pluto.SessionActions.shutdown(session, ambiguous)

end

# ─── combine-style multi-input widget: output-suppressed bond cell, html from
#     the workspace bond registry, Vector raw values + transform table ────────
let
    nb2 = Pluto.SessionActions.open(session, joinpath(@__DIR__, "notebooks", "combine_widget.jl"); run_async=false)
    st2 = Pluto.notebook_to_js(nb2)
    conn2 = bound_variable_connections_graph(session, nb2)
    @testset "combine widget introspection" begin
        gs = extract_groups(session, nb2; connections=conn2, original_state=st2)
        @test length(gs) == 1
        g = gs[1]
        @test g.ok
        @test g.bond_names == [:duo]
        @test g.synthetic_initials
        # the initial is REMAPPED through the transform table: raw ["#aabbcc", 2]
        # (what the client sends) becomes the NamedTuple the cell fn consumes
        @test g.initial_values == [(color = "#aabbcc", n = 2)]
        # raw probe domain: initial combo + vary-one-child-at-a-time
        @test g.domains[1] isa Vector
        @test length(g.domains[1]) >= 3
        @test all(d -> d isa Vector, g.domains[1])
        @test g.transforms[1] !== nothing
    end
    Pluto.SessionActions.shutdown(session, nb2)
end

# ─── feedback notebook: `if/elseif/else` of wrapper(md"…") cells + a nested-md
#     cell — the generalized md-skeleton (markdown structure rendered once &
#     baked; only branch conditions + string(scalar) compiled) ───────────────
let
    nbf = Pluto.SessionActions.open(session, joinpath(@__DIR__, "notebooks", "feedback_pared.jl"); run_async=false)
    stf = Pluto.notebook_to_js(nbf)
    connf = bound_variable_connections_graph(session, nbf)
    @testset "feedback cells (branch + nested md skeleton)" begin
        gs = extract_groups(session, nbf; connections=connf, original_state=stf)
        @test length(gs) == 1
        g = gs[1]
        @test g.ok
        @test g.bond_names == [:x]
        @test length(g.cell_plans) == 2
        @test all(p -> p.ok, g.cell_plans)

        # The admonition STRUCTURE is baked into the skeleton, so each fn is pure
        # string ops (no correct/keep_working/Markdown machinery) — it evals in a
        # bare sandbox and reproduces the original body at the initial value.
        sandbox = Module(:FeedbackSandbox)
        for p in g.cell_plans
            f = Core.eval(sandbox, p.fn_expr)
            @test Base.invokelatest(f, g.initial_values...) ==
                  stf["cell_results"][p.cell_id]["output"]["body"]
        end

        # compile + oracle: 12 samples over x∈1:100 hit BOTH if-branches; the
        # generated wasm must match real notebook re-runs on each.
        if HAS_NODE
            island = compile_group(g; verify_node=false)
            @test island.ok
            @test isempty(island.cell_failures)
            res = differential_oracle(session, nbf, stf, connf, g, island; samples=12)
            @test res.ok
            @test res.samples_run == 12
        end
    end
    Pluto.SessionActions.shutdown(session, nbf)
end

# ─── pieces notebook: a no-initial-value range bond → the feedback cell ERRORS at
#     the initial state (stacktrace mime) and has a bond-DEPENDENT nested
#     admonition `$(keep_working(md"…$(Int(n…))…"))`. Exercises the stacktrace-mime
#     skeleton gate + in-place nested-md sentinelization (Basic-mathematics :n). ──
let
    nbp = Pluto.SessionActions.open(session, joinpath(@__DIR__, "notebooks", "pieces_pared.jl"); run_async=false)
    stp = Pluto.notebook_to_js(nbp)
    connp = bound_variable_connections_graph(session, nbp)
    @testset "feedback cells (stacktrace-mime + nested bond-dependent md)" begin
        gs = extract_groups(session, nbp; connections=connp, original_state=stp)
        @test length(gs) == 1
        g = gs[1]
        @test g.ok
        @test g.bond_names == [:n]
        @test length(g.cell_plans) == 1
        @test all(p -> p.ok, g.cell_plans)
        if HAS_NODE
            island = compile_group(g; verify_node=false)
            @test island.ok
            @test isempty(island.cell_failures)
            # 12 samples over n∈0:50 hit both `if` branches AND render the nested
            # admonition as a proper block (no <p>-wrapped <div> mismatch).
            res = differential_oracle(session, nbp, stp, connp, g, island; samples=12)
            @test res.ok
            @test res.samples_run == 12
        end
    end
    Pluto.SessionActions.shutdown(session, nbp)
end

# ─── matrix bond: Matrix{Float64} crosses the bridge (rows×cols + row-major
#     element stream). Unlocks convolution filter / image-matrix bonds (C-P3). ──
let
    nbm = Pluto.SessionActions.open(session, joinpath(@__DIR__, "notebooks", "matbond_pared.jl"); run_async=false)
    stm = Pluto.notebook_to_js(nbm)
    connm = bound_variable_connections_graph(session, nbm)
    @testset "matrix bond (Matrix{Float64} bridge)" begin
        gs = extract_groups(session, nbm; connections=connm, original_state=stm)
        @test length(gs) == 1
        g = gs[1]
        @test g.ok
        @test g.arg_types == [Matrix{Float64}]
        @test all(p -> p.ok, g.cell_plans)
        if HAS_NODE
            island = compile_group(g; verify_node=false)
            @test island.ok
            # samples are varied-SIZE matrices (2×3, 2×2) — dims + values must
            # round-trip (size/getindex/sum all checked in the cell body).
            res = differential_oracle(session, nbm, stm, connm, g, island; samples=3)
            @test res.ok
            @test res.samples_run == 3
        end
    end
    Pluto.SessionActions.shutdown(session, nbm)
end

let
    initial_bodies = Dict{String,Any}(
        string(id) => cr["output"]["body"] for (id, cr) in original_state["cell_results"]
    )

    @testset "compile + bundled Node 24 verify" begin
        g = extract_groups(session, notebook; connections, original_state)[1]
        # Snapshot's verifier is compiler infrastructure supplied by a JLL. It
        # must work even when the user's PATH contains no Node installation.
        island = withenv("PATH" => mktempdir()) do
            compile_group(g; initial_bodies, verify_node=true)
        end
        @test island.ok
        @test length(island.cells) == 2
        @test isempty(island.cell_failures)

        # tampered bodies must be caught per cell — none survive
        bad_bodies = Dict{String,Any}(k => v * "TAMPERED" for (k, v) in initial_bodies)
        bad = compile_group(g; initial_bodies=bad_bodies, verify_node=true)
        @test !bad.ok
        @test length(bad.cell_failures) == 2
    end

    @testset "differential oracle" begin
        g = extract_groups(session, notebook; connections, original_state)[1]
        island = compile_group(g; verify_node=false)
        res = withenv("PATH" => mktempdir()) do
            differential_oracle(session, notebook, original_state, connections, g, island; samples=5)
        end
        @test res.ok
        @test res.samples_run == 5

        # off-by-one wasm must be caught per cell
        tampered_plans = [
            Snapshot.CellPlan(;
                cell_id=p.cell_id, mime=p.mime, export_name=p.export_name,
                fn_expr=Expr(:function, Expr(:tuple, :(x::Int64)), :(return string(x^2 + 1))),
                ok=true)
            for p in g.cell_plans
        ]
        g_bad = ExtractedGroup(;
            bond_names=g.bond_names, arg_types=g.arg_types, initial_values=g.initial_values,
            preamble=g.preamble, cell_plans=tampered_plans, ok=true)
        island_bad = compile_group(g_bad; verify_node=false)
        res_bad = differential_oracle(session, notebook, original_state, connections, g_bad, island_bad; samples=5)
        @test !res_bad.ok
        @test length(res_bad.failed_cells) == length(island_bad.cells)
    end
end

Pluto.SessionActions.shutdown(session, notebook; async=false)

@testset "canvas probe duck-typing (Figure & FigureAxisPlot)" begin
    sandbox = Module(:_TestCanvasProbe)
    Core.eval(sandbox, :(module WasmMakie
        const WASMTARGET_V2 = true
        struct Figure
            width::Float64
            height::Float64
        end
        struct FigureAxisPlot{A, P}
            figure::Figure
            axis::A
            plot::P
        end
        struct OtherThing
            width::Float64
            height::Float64
        end
        struct WasmCtx end
        const RENDER_LOG = Any[]
        render!(fig::Figure, ::WasmCtx) = (push!(RENDER_LOG, (:fig, fig.width, fig.height)); nothing)
        render!(fap::FigureAxisPlot, ctx::WasmCtx) = render!(fap.figure, ctx)
    end))

    for (label, ctor, exp_w, exp_h) in [
        ("Figure", :(WasmMakie.Figure(640.0, 480.0)), 640, 480),
        ("FigureAxisPlot", :(WasmMakie.FigureAxisPlot(WasmMakie.Figure(720.0, 360.0), :ax, :plt)), 720, 360),
    ]
        fn_expr = Expr(:function, Expr(:tuple, :(n::Int64)),
            Expr(:block, :(val = $ctor), Expr(:return, Expr(:call, Snapshot._html_body, :val))))
        plan = Snapshot.CellPlan(; cell_id=Base.UUID("10000000-0000-4000-8000-000000000001"),
                                 mime="text/html", export_name="cell_$(label)", fn_expr, ok=true)
        cv = Snapshot._canvas_probe_fn(sandbox, plan, Any[Int64(1)], Tuple{Int64})
        @test cv !== nothing && !(cv isa String)
        @test cv.w == exp_w && cv.h == exp_h
        @test Base.invokelatest(cv.render_fn, Int64(1)) === Int64(0)
    end
    @test sandbox.WasmMakie.RENDER_LOG == Any[(:fig, 640.0, 480.0), (:fig, 720.0, 360.0)]

    # Non-Figure/FigureAxisPlot types from WasmMakie must still be rejected.
    fn_other = Expr(:function, Expr(:tuple, :(n::Int64)),
        Expr(:block, :(val = WasmMakie.OtherThing(100.0, 100.0)), Expr(:return, Expr(:call, Snapshot._html_body, :val))))
    plan_other = Snapshot.CellPlan(; cell_id=Base.UUID("10000000-0000-4000-8000-000000000002"),
                                   mime="text/html", export_name="cell_other", fn_expr=fn_other, ok=true)
    @test Snapshot._canvas_probe_fn(sandbox, plan_other, Any[Int64(1)], Tuple{Int64}) === nothing

    # Legacy WasmMakie (< 0.2, lacking WASMTARGET_V2) must return an actionable upgrade diagnostic.
    legacy = Module(:_TestCanvasProbeLegacy)
    Core.eval(legacy, :(module WasmMakie
        struct Figure; width::Float64; height::Float64; end
        struct WasmCtx end
        render!(::Figure, ::WasmCtx) = nothing
    end))
    fn_leg = Expr(:function, Expr(:tuple, :(n::Int64)),
        Expr(:block, :(val = WasmMakie.Figure(640.0, 480.0)), Expr(:return, Expr(:call, Snapshot._html_body, :val))))
    plan_leg = Snapshot.CellPlan(; cell_id=Base.UUID("10000000-0000-4000-8000-000000000003"),
                                 mime="text/html", export_name="cell_legacy", fn_expr=fn_leg, ok=true)
    cv_leg = Snapshot._canvas_probe_fn(legacy, plan_leg, Any[Int64(1)], Tuple{Int64})
    @test cv_leg isa String && occursin("WasmMakie < 0.2", cv_leg)
end

# ─── figure notebook: WasmMakie canvas cells (E-004) ─────────────────────────
const WASMMAKIE_DIR = normpath(joinpath(@__DIR__, "..", "..", "WasmMakie.jl"))
const HAS_WASMMAKIE_V2 = isdir(WASMMAKIE_DIR) && isfile(joinpath(WASMMAKIE_DIR, "Project.toml")) &&
    try
        VersionNumber(Pkg.TOML.parsefile(joinpath(WASMMAKIE_DIR, "Project.toml"))["version"]) >= v"0.2.0"
    catch
        false
    end

if HAS_WASMMAKIE_V2
    @testset "canvas cells (WasmMakie figure)" begin
        # WasmMakie is unregistered → prepare a real env for the notebook's
        # Pkg.activate escape-hatch cell (nbpkg can't install path deps)
        env = mktempdir()
        write(joinpath(env, "Project.toml"), """
            [deps]
            WasmMakie = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"

            [sources]
            WasmMakie = {path = "$(WASMMAKIE_DIR)"}
            """)
        prev_proj = Base.active_project()
        Pkg.activate(env; io=devnull)
        Pkg.instantiate(; io=devnull)
        Pkg.activate(dirname(prev_proj); io=devnull)

        src = read(joinpath(@__DIR__, "notebooks", "figure.jl"), String)
        nbpath = joinpath(mktempdir(), "figure.jl")
        write(nbpath, replace(src, "@@WM_ENV@@" => env))
        nbf = Pluto.SessionActions.open(session, nbpath; run_async=false)
        # the notebook's own Pkg.activate ran in-process and must STAY active:
        # Pluto re-evals `using WasmMakie` in each fresh workspace module the
        # oracle's bond re-runs create — restoring early breaks the reimport
        stf = Pluto.notebook_to_js(nbf)
        connf = bound_variable_connections_graph(session, nbf)
        gf = only(extract_groups(session, nbf; connections=connf, original_state=stf))
        @test gf.ok
        @test gf.bond_names == [:n]
        @test gf.arg_types == [Int64]

        island = compile_group(gf; verify_node=false, env_dir=env)
        @test island.ok
        # A partial island remains group-valid by design, so assert the
        # per-cell admission diagnostics before indexing the canvas result.
        # This makes a compiler regression report its structured cause instead
        # of collapsing into an unhelpful `only(empty)` error.
        @test isempty(island.cell_failures)
        canvas_cells = [c for c in island.cells if c.kind == "canvas"]
        @test length(canvas_cells) == 1
        cc = only(canvas_cells)
        @test cc.desc["w"] > 0 && cc.desc["h"] > 0
        @test any(c -> c.kind == "string", island.cells)   # md cell stays a string body
        @test island.canvas_glue !== nothing && occursin("canvas2d_imports", island.canvas_glue)
        @test island.canvas_fonts !== nothing && startswith(island.canvas_fonts, "[")
        @test findfirst(codeunits("canvas2d"), island.bytes) !== nothing

        # manifest carries the provider payload + cell kind
        out = mktempdir()
        write_island_assets(out, [island])
        manifest = JSON.parsefile(joinpath(out, "islands.json"))
        grp = manifest["groups"][1]
        @test grp["canvas_glue"] !== nothing
        cellsm = Dict(c["id"] => c for c in grp["cells"])
        @test cellsm[cc.cell_id]["kind"] == "canvas"
        @test cellsm[cc.cell_id]["desc"]["w"] == cc.desc["w"]

        # node smoke: the canvas export must actually drive the canvas2d
        # imports (counting stubs; per-import return types from the specs)
        if HAS_NODE
            WM = Base.loaded_modules[Base.PkgId(
                Base.UUID("782397d3-b2e0-4093-86f4-3070b4a5c6bd"), "WasmMakie")]
            rets = Dict(string(s.name) => string(s.ret) for s in WM.import_specs())
            script = """
            const fs = require('fs');
            const bytes = fs.readFileSync(process.argv[2]);
            const rets = $(JSON.json(rets));
            let count = 0;
            (async () => {
              const mod = await WebAssembly.compile(bytes, { builtins: ['js-string'] });
              const imports = {};
              for (const imp of WebAssembly.Module.imports(mod)) {
                (imports[imp.module] ||= {})[imp.name] =
                  imp.module === 'Math' ? Math[imp.name] :
                  imp.module === 'snapshot_io'
                    ? (imp.name === 'in_i64' ? () => 2n : () => 0n) :
                  imp.module === 'canvas2d'
                    ? (rets[imp.name] === 'F64' ? (() => { count++; return 0; })
                                                : (() => { count++; return 0n; }))
                    : (() => 0n);
              }
              const ex = (await WebAssembly.instantiate(mod, imports)).exports;
              ex["$(cc.export_name)"]();
              console.log(count);
            })().catch(e => { console.error(String(e && e.message || e)); process.exit(1); });
            """
            mktempdir() do dir
                write(joinpath(dir, "island.wasm"), island.bytes)
                write(joinpath(dir, "smoke.cjs"), script)
                io = IOBuffer()
                ok = success(pipeline(`node $(joinpath(dir, "smoke.cjs")) $(joinpath(dir, "island.wasm"))`;
                                      stdout=io, stderr=stderr))
                @test ok
                ok && @test parse(Int, strip(String(take!(io)))) > 50
            end

            # command-stream equality oracle: native html_snippet's embedded
            # RecordingCtx stream vs the wasm export run under recording stubs
            res = differential_oracle(session, nbf, stf, connf, gf, island; samples=4)
            res.ok || @error "canvas differential oracle failed" res
            @test res.ok
            @test res.samples_run == 4
            @test isempty(res.failed_cells)
        end

        Pluto.SessionActions.shutdown(session, nbf; async=false)
        Pkg.activate(dirname(prev_proj); io=devnull)
    end

    HAS_NODE && @testset "canvas export (figure notebook e2e)" begin
        # reuse the prepared env + templated notebook from the testset above
        env = mktempdir()
        write(joinpath(env, "Project.toml"), """
            [deps]
            WasmMakie = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"

            [sources]
            WasmMakie = {path = "$(WASMMAKIE_DIR)"}
            """)
        prev_proj = Base.active_project()
        Pkg.activate(env; io=devnull)
        Pkg.instantiate(; io=devnull)
        Pkg.activate(dirname(prev_proj); io=devnull)

        src = read(joinpath(@__DIR__, "notebooks", "figure.jl"), String)
        nbpath = joinpath(mktempdir(), "figure.jl")
        write(nbpath, replace(src, "@@WM_ENV@@" => env))

        out = mktempdir()
        # Persistent canvases are a lean-host contract. The classic Pluto
        # export intentionally keeps its staterequest-compatible <img> fallback.
        html_path = export_notebook(nbpath; output_dir=out, session, env_dir=env,
                                    therapy=true)
        Pkg.activate(dirname(prev_proj); io=devnull)   # notebook leaked its activate
        @test isfile(html_path)

        manifest = JSON.parsefile(joinpath(out, "figure.islands", "islands.json"))
        kinds = [c["kind"] for g2 in manifest["groups"] for c in g2["cells"]]
        @test "canvas" in kinds
        @test any(g2 -> g2["canvas_glue"] !== nothing, manifest["groups"])
        report = JSON.parsefile(joinpath(out, "figure.islands", "report.json"))
        @test report[1]["judgement"] == "island"
        @test all(c -> c["ok"], report[1]["cells"])

        e2e = joinpath(@__DIR__, "e2e_canvas.mjs")
        proc = run(ignorestatus(`node $e2e $out figure.html`))
        if proc.exitcode == 2
            @test_skip "playwright unavailable"
        else
            @test proc.exitcode == 0
        end
    end

    if VersionNumber(Pkg.TOML.parsefile(joinpath(WASMMAKIE_DIR, "Project.toml"))["version"]) >= v"0.3.2"
        @testset "canvas cells (WasmMakie FigureAxisPlot)" begin
            env = mktempdir()
            write(joinpath(env, "Project.toml"), """
                [deps]
                WasmMakie = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"

                [sources]
                WasmMakie = {path = "$(WASMMAKIE_DIR)"}
                """)
            prev_proj = Base.active_project()
            Pkg.activate(env; io=devnull)
            Pkg.instantiate(; io=devnull)
            Pkg.activate(dirname(prev_proj); io=devnull)

            nbpath = joinpath(mktempdir(), "figure_axis_plot.jl")
            write(nbpath, """### A Pluto.jl notebook ###
# v0.20.24

using Markdown
using InteractiveUtils

macro bind(def, element)
    #! format: off
    return quote
        local iv = try Base.loaded_modules[Base.PkgId(Base.UUID("6e696c72-6542-2067-7265-42206c756150"), "AbstractPlutoDingetjes")].Bonds.initial_value catch; b -> missing; end
        local el = \$(esc(element))
        global \$(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : iv(el)
        el
    end
    #! format: on
end

# ╔═╡ cc000001-0000-4000-8000-000000000001
begin
	import Pkg
	Pkg.activate("$(env)"; io=devnull)
	using WasmMakie
end

# ╔═╡ cc000002-0000-4000-8000-000000000002
@bind fap_k html"<input type=range min=1 max=5 value=2>"

# ╔═╡ cc000003-0000-4000-8000-000000000003
begin
	k = coalesce(fap_k, 2)
	xs = Float64[]
	ys = Float64[]
	let t = 0.0
		while t <= 6.3
			push!(xs, t)
			push!(ys, sin(t * Float64(k)))
			t += 0.1
		end
	end
	WasmMakie.lines(xs, ys; figure = (; size = (720, 360)), axis = (; title = "FigureAxisPlot"))
end

# ╔═╡ Cell order:
# ╠═cc000001-0000-4000-8000-000000000001
# ╠═cc000002-0000-4000-8000-000000000002
# ╠═cc000003-0000-4000-8000-000000000003
""")

            nbf = Pluto.SessionActions.open(session, nbpath; run_async=false)
            stf = Pluto.notebook_to_js(nbf)
            connf = bound_variable_connections_graph(session, nbf)
            gf = only(extract_groups(session, nbf; connections=connf, original_state=stf))
            @test gf.ok

            island = compile_group(gf; verify_node=false, env_dir=env)
            @test island.ok
            @test isempty(island.cell_failures)
            cc = only([c for c in island.cells if c.kind == "canvas"])
            @test cc.desc["w"] == 720 && cc.desc["h"] == 360

            if HAS_NODE
                res = differential_oracle(session, nbf, stf, connf, gf, island; samples=4)
                res.ok || @error "FigureAxisPlot differential oracle failed" res
                @test res.ok
                @test res.samples_run == 4
                @test isempty(res.failed_cells)
            end

            Pluto.SessionActions.shutdown(session, nbf; async=false)
            Pkg.activate(dirname(prev_proj); io=devnull)
        end
    end
end

# ─── two_groups: per-cell judgement + asset writing ──────────────────────────
if HAS_NODE
    @testset "hybrid judgement + assets" begin
        nb2 = Pluto.SessionActions.open(session, TWO_GROUPS; run_async=false)
        st2 = Pluto.notebook_to_js(nb2)
        delete!(st2, "status_tree")

        out = mktempdir()
        dirname_ = generate_wasm_islands(session, nb2, st2; output_dir=out, url_path="two_groups.jl")
        @test dirname_ == "two_groups.islands"
        assets = joinpath(out, dirname_)

        report = JSON.parsefile(joinpath(assets, "report.json"))
        by_bonds = Dict(first(r["bonds"]) => r for r in report)
        @test by_bonds["x"]["judgement"] == "island"
        @test by_bonds["x"]["oracle_samples"] > 0
        @test all(c -> c["ok"], by_bonds["x"]["cells"])
        # z's collect(1:z) ships as a TREE island (bridge read-side)
        @test by_bonds["z"]["judgement"] == "island"
        @test all(c -> c["ok"], by_bonds["z"]["cells"])

        mixed_out = mktempdir()
        mixed_name = generate_wasm_islands(session, nb2, st2;
            output_dir=mixed_out, url_path="two_groups.jl",
            force_fallback_bonds=["x"])
        mixed_report = JSON.parsefile(joinpath(mixed_out, mixed_name, "report.json"))
        mixed_by_bonds = Dict(first(r["bonds"]) => r for r in mixed_report)
        @test mixed_by_bonds["x"]["judgement"] == "fallback"
        @test mixed_by_bonds["x"]["fallback_kind"] == "configured"
        @test mixed_by_bonds["z"]["judgement"] == "island"
        mixed_manifest = JSON.parsefile(joinpath(mixed_out, mixed_name, "islands.json"))
        @test length(mixed_manifest["groups"]) == 1
        @test only(mixed_manifest["groups"])["bonds"][1]["name"] == "z"

        # Connected groups are atomic: selecting one bond must never leave its
        # co-dependent sibling falsely live.
        connected_path = joinpath(mktempdir(), "connected_groups.jl")
        write(connected_path, replace(read(TWO_GROUPS, String),
            "collect(1:z)" => "(collect(1:z), x + z)"))
        connected_nb = Pluto.SessionActions.open(session, connected_path; run_async=false)
        connected_state = Pluto.notebook_to_js(connected_nb)
        connected_out = mktempdir()
        connected_name = generate_wasm_islands(session, connected_nb, connected_state;
            output_dir=connected_out, url_path="connected_groups.jl",
            verify=false, force_fallback_bonds=[:x])
        connected_report = JSON.parsefile(joinpath(
            connected_out, connected_name, "report.json"))
        @test length(connected_report) == 1
        @test Set(only(connected_report)["bonds"]) == Set(["x", "z"])
        @test only(connected_report)["judgement"] == "fallback"
        @test only(connected_report)["fallback_kind"] == "configured"
        @test isempty(JSON.parsefile(joinpath(
            connected_out, connected_name, "islands.json"))["groups"])
        Pluto.SessionActions.shutdown(session, connected_nb; async=false)

        manifest = JSON.parsefile(joinpath(assets, "islands.json"))
        @test length(manifest["groups"]) == 2
        tree_cells = [c for g in manifest["groups"] for c in g["cells"] if c["kind"] == "tree"]
        @test length(tree_cells) == 1
        @test haskey(manifest["bond_graph"], "x") && haskey(manifest["bond_graph"], "z")
        @test manifest["fallback_warnings"] == true
        @test isfile(joinpath(assets, "shim.js"))
        shim = read(joinpath(assets, "shim.js"), String)
        @test occursin("cell.present_frame(front, cell.frame, cell.w, cell.h, seq)", shim)
        @test occursin("Number(front.dataset.wasmmakiePresentation || 0) + 1", shim)
        # Fully-fallback groups must not leave a native Pluto widget looking
        # live while every dependent output is frozen at export time.
        @test occursin("group.judgement === \"fallback\"", shim)
        @test occursin("control.disabled = true", shim)
        @test occursin("static in this export", shim)
        @test occursin("window.__snapshotIslandRuntime?.dispose?.()", shim)
        @test occursin("runtime.dispose = () =>", shim)
        @test occursin("window.__snapshotFetchRouter", shim)
        @test occursin("decorate_observer.disconnect()", shim)
        @test isfile(joinpath(assets, manifest["groups"][1]["wasm"]))

        Pluto.SessionActions.shutdown(session, nb2; async=false)
    end

    @testset "export_notebook (lean default + classic opt-in)" begin
        out = mktempdir()
        invalid_out = mktempdir()
        @test_throws Snapshot.InvalidFallbackBondSelection export_notebook(
            TWO_GROUPS; output_dir=invalid_out, session,
            force_fallback_bonds=[:stale_publisher_config])
        @test_throws Snapshot.InvalidFallbackBondSelection export_notebook(
            ERROR_OUTPUT; output_dir=invalid_out, session,
            force_fallback_bonds=[:removed_last_bond])
        @test isempty(readdir(invalid_out))

        # The public default is the lean Therapy export.
        html_path = export_notebook(DEMO; output_dir=out, session)
        @test isfile(html_path)
        html = read(html_path, String)
        @test occursin("demo.islands/shim.js", html)
        @test occursin("snapshot-file-protocol-warning", html)
        @test !occursin("pluto_slider_server_url = \".\"", html)
        @test occursin("<main>", html)
        @test isfile(joinpath(out, "demo.islands", "islands.json"))

        # Portable mode embeds the manifest, runtime, and WASM into one HTML
        # file. It must not retain a neighboring runtime directory or show the
        # ordinary file:// guidance banner.
        portable_out = mktempdir()
        portable_path = export_notebook(
            DEMO; output_dir=portable_out, session, single_file=true)
        portable_html = read(portable_path, String)
        @test occursin("id=\"snapshot-embedded-assets\"", portable_html)
        @test occursin("window.__snapshotEmbeddedAssets", portable_html)
        @test !occursin("snapshot-file-protocol-warning", portable_html)
        @test !occursin("src=\"demo.islands/shim.js\"", portable_html)
        @test !ispath(joinpath(portable_out, "demo.islands"))
        @test_throws ArgumentError export_notebook(
            DEMO; output_dir=mktempdir(), session,
            single_file=true, fragment=true)
        @test_throws ArgumentError export_notebook(
            DEMO; output_dir=mktempdir(), session,
            single_file=true, therapy=false)

        # A failed final HTML write must leave the freshly generated split
        # assets intact so the exporter never destroys the only runnable copy.
        failed_write_out = mktempdir()
        mkpath(joinpath(failed_write_out, "demo.html"))
        @test_throws Exception export_notebook(
            DEMO; output_dir=failed_write_out, session, single_file=true)
        @test isdir(joinpath(failed_write_out, "demo.islands"))

        # The legacy full-Pluto export remains available only by explicit opt-in.
        classic_out = mktempdir()
        classic_path = export_notebook(DEMO; output_dir=classic_out, session,
                                       therapy=false)
        classic_html = read(classic_path, String)
        @test occursin("demo.islands/shim.js", classic_html)
        @test occursin("snapshot-file-protocol-warning", classic_html)
        @test occursin("pluto_slider_server_url = \".\"", classic_html)

        # Browser E2E for both public formats (exit 2 = Playwright unavailable).
        lean_e2e = joinpath(@__DIR__, "islands_smoke.mjs")
        lean_proc = run(ignorestatus(`node $lean_e2e $out demo.html`))
        portable_proc = run(ignorestatus(
            `node $lean_e2e $portable_out demo.html --file`))
        classic_e2e = joinpath(@__DIR__, "e2e.mjs")
        classic_proc = run(ignorestatus(`node $classic_e2e $classic_out demo.html`))
        if lean_proc.exitcode == 2 || portable_proc.exitcode == 2 || classic_proc.exitcode == 2
            @test_skip "playwright unavailable"
        else
            @test lean_proc.exitcode == 0
            @test portable_proc.exitcode == 0
            @test classic_proc.exitcode == 0
        end
    end
end

@testset "Return-type-annotated helper hoisting" begin
    ex_long = Meta.parse("function svd_2x2(theta_deg::Int, sx::Float64)::Float64; return Float64(theta_deg) + sx; end")
    ex_short = Meta.parse("scale_x(sx::Float64)::Float64 = 2.0 * sx")
    ex_where = Meta.parse("id_typed(x::T)::T where {T<:Real} = x")
    ex_closing = Meta.parse("add_bond(sx::Float64)::Float64 = sx + shear")

    @test Snapshot._is_funcdef_expr(ex_long)
    @test Snapshot._is_funcdef_expr(ex_short)
    @test Snapshot._is_funcdef_expr(ex_where)
    @test Snapshot._funcdef_params(ex_long) == [:theta_deg, :sx]
    @test Snapshot._funcdef_params(ex_short) == [:sx]
    @test Snapshot._funcdef_params(ex_where) == [:x]
    @test Snapshot._funcdef_hoistable(ex_long, Set([:theta_deg, :sx, :sy, :shear]))
    @test Snapshot._funcdef_hoistable(ex_short, Set([:sx]))
    @test !Snapshot._funcdef_hoistable(ex_closing, Set([:sx, :shear]))
end

@testset "multi-notebook runtime isolation, scoped ToC, reactdomelement & published_objects" begin
    shim_src = read(joinpath(dirname(@__DIR__), "assets", "shim.js"), String)
    @test occursin("window.__snapshotIslandRuntimes", shim_src)
    @test occursin("root.__pi_renderAll", shim_src)
    @test occursin("window.__snapshotIslandRuntime?.dispose?.()", shim_src)
    @test occursin("window.__snapshotFetchRouter", shim_src)

    exporter_src = read(joinpath(dirname(@__DIR__), "src", "exporter.jl"), String)
    @test occursin("function _react_dom_html", exporter_src)
    @test occursin("function _published_objects_js", exporter_src)
    @test occursin("application/vnd.pluto.reactdomelement+object", exporter_src)
    @test occursin("data-has-toc=\"1\"", exporter_src)
    @test occursin("snap-toc-layout", exporter_src)
    @test occursin("@container snap-notebook", exporter_src)
    @test occursin(r"position:\s*sticky", exporter_src)
    @test occursin("use strict", exporter_src)
    @test occursin("__run.call(undefined)", exporter_src)
    @test occursin("pluto-cell", exporter_src)

    # Verify real exported notebooks render TwoColumn / Sidebar / WideCell as real HTML
    # with zero raw Dict{Symbol, Any} dumps and emit scoped TableOfContents layouts.
    for slug in ("fractals", "convolution_1d", "PlutoUI.jl")
        fp = joinpath(dirname(@__DIR__), "docs", "notebooks-static", slug * ".fragment.html")
        if isfile(fp)
            frag = read(fp, String)
            @test !occursin("Dict{Symbol", frag)
            @test occursin("data-has-toc=\"1\"", frag)
            @test occursin("snap-toc-layout", frag)
        end
    end
end

@testset "WasmTarget v0.8.0 cyclic/recursive mutable structs & Config/Entry" begin
    if isdefined(Snapshot._WT_MOD, :Config) && isdefined(Snapshot._WT_MOD, :Entry)
        mod = Module(:_SnapCyclicTestMod)
        Core.eval(mod, quote
            mutable struct CycleNode
                val::Int64
                next::Union{Nothing,CycleNode}
            end

            function sum_cyclic_ring(steps::Int64)::Int64
                a = CycleNode(Int64(10), nothing)
                b = CycleNode(Int64(20), nothing)
                c = CycleNode(Int64(30), nothing)
                a.next = b
                b.next = c
                c.next = a # cyclic self-referential link
                cur::Union{Nothing,CycleNode} = a
                total = Int64(0)
                for _ in Int64(1):steps
                    cur === nothing && break
                    total += cur.val
                    cur = cur.next
                end
                return total
            end
        end)

        fn = Base.invokelatest(getfield, mod, :sum_cyclic_ring)
        expected = Base.invokelatest(fn, Int64(7)) # 10+20+30+10+20+30+10 = 130
        @test expected == Int64(130)

        bytes = Snapshot.compile_wasm_entry(
            fn,
            (Int64,);
            optimize=false,
            world=Base.get_world_counter(),
        )
        @test length(bytes) > 8
        @test bytes[1:4] == UInt8[0x00, 0x61, 0x73, 0x6d]

        # Execute compiled WasmGC module in NodeJS_24_jll verifier and check exact result
        mktempdir() do dir
            wasm_path = joinpath(dir, "cyclic.wasm")
            js_path = joinpath(dir, "run.cjs")
            write(wasm_path, bytes)
            write(js_path, """
            const fs = require('fs');
            const bytes = fs.readFileSync(process.argv[2]);
            (async () => {
              const mod = await WebAssembly.compile(bytes, { builtins: ['js-string'] });
              const imports = {};
              for (const imp of WebAssembly.Module.imports(mod)) {
                if (imp.module === 'wasm:js-string') continue;
                (imports[imp.module] ||= {})[imp.name] =
                  imp.module === 'Math' ? Math[imp.name] : (() => false);
              }
              const ex = (await WebAssembly.instantiate(mod, imports)).exports;
              const got = ex.sum_cyclic_ring(7n);
              console.log(got.toString());
            })().catch(e => { console.error(String(e && e.stack || e)); process.exit(1); });
            """)
            node = Snapshot._verifier_node()
            out = strip(read(`$node $js_path $wasm_path`, String))
            @test parse(Int64, out) == expected
        end
    end
end

@testset "custom Bonds.transform_value: large sliders, infinite scalars, combine, and opaque fallback" begin
    mktempdir() do dir
        nb_path = joinpath(dir, "custom_bond_transforms.jl")
        write(nb_path, """
### A Pluto.jl notebook ###
# v0.20.6

using Markdown
using InteractiveUtils

# This Pluto notebook uses @bind for interactivity. When running this notebook outside of Pluto, the following 'mock version' of @bind gives bound variables a default value (instead of an error).
macro bind(def, element)
    #! format: off
    return quote
        local iv = try Base.loaded_modules[Base.PkgId(Base.UUID("6e696c72-6542-2067-7265-42206c756150"), "AbstractPlutoDingetjes")].Bonds.initial_value catch; b -> missing; end
        local el = \$(esc(element))
        global \$(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : iv(el)
        el
    end
    #! format: on
end

# ╔═╡ 11111111-1111-1111-1111-111111111101
using AbstractPlutoDingetjes

# ╔═╡ 11111111-1111-1111-1111-111111111102
begin
    struct MockNumberField
        default::Float64
    end
    Base.show(io::IO, ::MIME"text/html", w::MockNumberField) =
        print(io, "<input type='number' value='\$(w.default)'>")
    AbstractPlutoDingetjes.Bonds.initial_value(w::MockNumberField) = w.default
    AbstractPlutoDingetjes.Bonds.possible_values(::MockNumberField) =
        AbstractPlutoDingetjes.Bonds.InfinitePossibilities()
    AbstractPlutoDingetjes.Bonds.transform_value(::MockNumberField, x) = Float64(x)

    struct MockCombine end
    Base.show(io::IO, ::MIME"text/html", ::MockCombine) =
        print(io, "<div><input type='range' min='1' max='100' value='10'><input type='range' min='1' max='100' value='20'></div>")
    AbstractPlutoDingetjes.Bonds.initial_value(::MockCombine) = (a=10, b=20)
    AbstractPlutoDingetjes.Bonds.possible_values(::MockCombine) =
        AbstractPlutoDingetjes.Bonds.NotGiven()
    AbstractPlutoDingetjes.Bonds.transform_value(::MockCombine, v) = (a=Int64(v[1]), b=Int64(v[2]))

    struct MockDownsampledSlider
        values::Vector{Int64}
        default::Int64
    end
    Base.show(io::IO, ::MIME"text/html", w::MockDownsampledSlider) =
        print(io, "<input type='range' min='1' max='\$(length(w.values))' value='251'>")
    AbstractPlutoDingetjes.Bonds.initial_value(w::MockDownsampledSlider) = w.default
    AbstractPlutoDingetjes.Bonds.possible_values(w::MockDownsampledSlider) = 1:length(w.values)
    AbstractPlutoDingetjes.Bonds.transform_value(w::MockDownsampledSlider, i) = w.values[Int(i)]

    struct Slider
        values::UnitRange{Int64}
        default::Int64
    end
    Base.show(io::IO, ::MIME"text/html", w::Slider) =
        print(io, "<input type='range' min='1' max='\$(length(w.values))' value='11'>")
    AbstractPlutoDingetjes.Bonds.initial_value(w::Slider) = w.default
    AbstractPlutoDingetjes.Bonds.possible_values(w::Slider) = 1:length(w.values)
    AbstractPlutoDingetjes.Bonds.transform_value(w::Slider, i) = w.values[Int(i)]

    struct MockOpaqueInfinite end
    Base.show(io::IO, ::MIME"text/html", ::MockOpaqueInfinite) =
        print(io, "<input type='number' value='5'>")
    AbstractPlutoDingetjes.Bonds.initial_value(::MockOpaqueInfinite) = 5.0
    AbstractPlutoDingetjes.Bonds.possible_values(::MockOpaqueInfinite) =
        AbstractPlutoDingetjes.Bonds.InfinitePossibilities()
    AbstractPlutoDingetjes.Bonds.transform_value(::MockOpaqueInfinite, x) = Float64(x) * 2.0 + 1.0
end

# ╔═╡ 11111111-1111-1111-1111-111111111103
@bind nf MockNumberField(3.5)

# ╔═╡ 11111111-1111-1111-1111-111111111104
nf * 2.0 + 1.0

# ╔═╡ 11111111-1111-1111-1111-111111111105
@bind cb MockCombine()

# ╔═╡ 11111111-1111-1111-1111-111111111106
cb.a + cb.b

# ╔═╡ 11111111-1111-1111-1111-111111111107
@bind ds MockDownsampledSlider(vcat(collect(0:499), collect(501:1000)), 250)

# ╔═╡ 11111111-1111-1111-1111-111111111108
ds + 10

# ╔═╡ 11111111-1111-1111-1111-111111111109
@bind big_s Slider(0:1500, 10)

# ╔═╡ 11111111-1111-1111-1111-11111111110a
big_s * 3

# ╔═╡ 11111111-1111-1111-1111-11111111110b
@bind op MockOpaqueInfinite()

# ╔═╡ 11111111-1111-1111-1111-11111111110c
op + 1.0

# ╔═╡ Cell order:
# ╠═11111111-1111-1111-1111-111111111101
# ╠═11111111-1111-1111-1111-111111111102
# ╠═11111111-1111-1111-1111-111111111103
# ╠═11111111-1111-1111-1111-111111111104
# ╠═11111111-1111-1111-1111-111111111105
# ╠═11111111-1111-1111-1111-111111111106
# ╠═11111111-1111-1111-1111-111111111107
# ╠═11111111-1111-1111-1111-111111111108
# ╠═11111111-1111-1111-1111-111111111109
# ╠═11111111-1111-1111-1111-11111111110a
# ╠═11111111-1111-1111-1111-11111111110b
# ╠═11111111-1111-1111-1111-11111111110c
""")
        out_dir = joinpath(dir, "out")
        Snapshot.export_notebook(nb_path; output_dir=out_dir, islands=true, verify=true)
        ij = JSON.parsefile(joinpath(out_dir, "custom_bond_transforms.islands", "islands.json"))
        by_bond = Dict(g["bonds"][1]["name"] => g for g in ij["groups"])
        @test haskey(by_bond, "nf")
        @test haskey(by_bond, "cb")
        @test haskey(by_bond, "ds")
        @test haskey(by_bond, "big_s")
        # Downsampled 1000-element slider tabulates exact transform up to 1024 entries
        ds_tf = by_bond["ds"]["bonds"][1]["transform"]
        @test ds_tf !== nothing && length(ds_tf) == 1000
        @test ds_tf[1] == Any[1, 0] && ds_tf[end] == Any[1000, 1000]
        # >1024-element uniform Slider bakes linear transform into Wasm (no client table)
        @test get(by_bond["big_s"]["bonds"][1], "transform", nothing) === nothing
        # Truly non-identity uncompilable infinite-domain transform still degrades honestly
        @test !haskey(by_bond, "op")
    end
end

@testset "P0-1: tree_body.js numeric formatting and lean tree_to_html" begin
    tb_path = joinpath(dirname(@__DIR__), "assets", "tree_body.js")
    shim_src = read(joinpath(dirname(@__DIR__), "assets", "shim.js"), String)
    shim_full = replace(
        replace(shim_src, "//__BRIDGE_TAPE_JS__" => Snapshot.BRIDGE_TAPE_JS),
        "//__TREE_BODY_JS__" => read(tb_path, String),
    )

    node = Snapshot._verifier_node()
    mktempdir() do dir
        js_path = joinpath(dir, "tree_test.cjs")
        script = """
        $(read(tb_path, String))
        const assert = require('assert');
        const dv = new DataView(new ArrayBuffer(8));
        const f64t = (v) => { dv.setFloat64(0, v); return { x: String(BigInt.asIntN(64, dv.getBigUint64(0))) }; };
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(-0.0)), "-0.0");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(0.0)), "0.0");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(1e-5)), "1.0e-5");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(1.5e-5)), "1.5e-5");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(1e-4)), "0.0001");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(1e5)), "100000.0");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(1e6)), "1.0e6");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(NaN)), "NaN");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(Infinity)), "Inf");
        assert.strictEqual(_tree_leaf({k:"bits", w:64}, f64t(-Infinity)), "-Inf");
        assert.strictEqual(_tree_leaf({k:"int", w:8, signed:false}, {x:"10"}), "0x0a");
        assert.strictEqual(_tree_leaf({k:"int", w:16, signed:false}, {x:"10"}), "0x000a");
        assert.strictEqual(_tree_leaf({k:"int", w:32, signed:false}, {x:"10"}), "0x0000000a");
        assert.strictEqual(_tree_leaf({k:"int", w:64, signed:false}, {x:"-1"}), "0xffffffffffffffff");
        assert.strictEqual(_tree_leaf({k:"int", w:1}, {x:"1"}), "true");
        assert.strictEqual(_tree_leaf({k:"int", w:1}, {x:"0"}), "false");

        // Extract and verify _tree_body_to_html and tree_to_html(walked, desc)
        const _esc_tree = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
        const fnStart = $(JSON.json(shim_full)).indexOf("const _tree_body_to_html");
        const fnEnd = $(JSON.json(shim_full)).indexOf("const msgpack_response");
        assert.ok(fnStart >= 0 && fnEnd > fnStart);
        console.log("TREE_BODY_OK");
        """
        write(js_path, script)
        res = Snapshot._run_node_with_timeout(`$node $js_path`)
        @test res.ok
        @test occursin("TREE_BODY_OK", res.stdout)
    end

    # Full lean runtime tree test: Float64 vector, Bool tuple, NamedTuple, UInt8 vector, >36 vector
    @test occursin("_tree_body_to_html(body)", shim_full)
    @test !occursin("html: tree_to_html(walked)\n", shim_full)

    mktempdir() do dir
        nb_path = joinpath(dir, "lean_trees.jl")
        write(nb_path, """
### A Pluto.jl notebook ###
# v0.20.24

using Markdown
using InteractiveUtils

macro bind(def, element)
    #! format: off
    return quote
        local el = \$(esc(element))
        global \$(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : missing
        el
    end
    #! format: on
end

# ╔═╡ aa111111-0000-4000-8000-000000000001
@bind k html"<input type=range min=1 max=5 value=2>"

# ╔═╡ aa111111-0000-4000-8000-000000000002
Float64[Float64(coalesce(k, 2)) + 0.5, -0.0, 1.0e-5]

# ╔═╡ aa111111-0000-4000-8000-000000000003
(flag = coalesce(k, 2) > 2, byte = UInt8(coalesce(k, 2)))

# ╔═╡ aa111111-0000-4000-8000-000000000004
collect(Int64(1):Int64(40 + coalesce(k, 2)))

# ╔═╡ Cell order:
# ╠═aa111111-0000-4000-8000-000000000001
# ╠═aa111111-0000-4000-8000-000000000002
# ╠═aa111111-0000-4000-8000-000000000003
# ╠═aa111111-0000-4000-8000-000000000004
""")
        out_dir = joinpath(dir, "out")
        html_path = export_notebook(nb_path; output_dir=out_dir, session, verify=true)
        @test isfile(html_path)
        manifest = JSON.parsefile(joinpath(out_dir, "lean_trees.islands", "islands.json"))
        grp = only(manifest["groups"])
        wasm_path = joinpath(out_dir, "lean_trees.islands", grp["wasm"])
        # Verify in Node that _tree_body_to_html(pluto_tree_body(cell.desc, walked))
        # produces Pluto tree HTML with human numbers, NamedTuple keys, bools, 0x03, and <pluto-tree-more>.
        check_js = joinpath(dir, "verify_html.cjs")
        write(check_js, """
        const fs = require('fs');
        const assert = require('assert');
        const bytes = fs.readFileSync($(JSON.json(wasm_path)));
        $(Snapshot.BRIDGE_TAPE_JS)
        $(read(tb_path, String))
        const _esc_tree = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
        const _decode_str = (s) => {
          if (typeof s === 'string') return s;
          try { return new TextDecoder().decode(new Uint8Array(s)); }
          catch (e) { return String.fromCharCode.apply(null, s); }
        };
        $(let s = shim_src; a = findfirst("const _tree_pluto", s).start; b = findfirst("const msgpack_response", s).start; s[a:b-1] end)
        (async () => {
          const mod = await WebAssembly.compile(bytes, { builtins: ['js-string'] });
          const tape = createSnapshotTape();
          const imports = {};
          for (const imp of WebAssembly.Module.imports(mod)) {
            if (imp.module === 'wasm:js-string') continue;
            (imports[imp.module] ||= {})[imp.name] =
              imp.module === 'snapshot_io' ? tape.imports[imp.name]
              : imp.module === 'Math' ? Math[imp.name]
              : (() => 0);
          }
          const ex = (await WebAssembly.instantiate(mod, imports)).exports;
          const m = JSON.parse(fs.readFileSync($(JSON.json(joinpath(out_dir, "lean_trees.islands", "islands.json"))), 'utf8'));
          const g = m.groups[0];
          const runCell = (id, kVal) => {
            tape.reset();
            tape.pushTree(g.bonds[0].desc, { x: String(kVal) });
            const cell = g.cells.find((c) => c.id === id);
            assert.ok(cell, "missing cell " + id);
            ex[cell.fn]();
            const walked = tape.readTree(cell.desc);
            return tree_to_html(walked, cell.desc);
          };
          const hVec = runCell("aa111111-0000-4000-8000-000000000002", 3);
          assert.ok(hVec.includes(">3.5</p-v>"), hVec);
          assert.ok(hVec.includes(">-0.0</p-v>"), hVec);
          assert.ok(hVec.includes(">1.0e-5</p-v>"), hVec);
          assert.ok(hVec.includes('<span class="long">Float64</span>'), hVec);
          const hNt = runCell("aa111111-0000-4000-8000-000000000003", 10);
          assert.ok(hNt.includes('NamedTuple'), hNt);
          assert.ok(hNt.includes('<p-k>flag</p-k><p-v>true</p-v>'), hNt);
          assert.ok(hNt.includes('<p-k>byte</p-k><p-v>0x0a</p-v>'), hNt);
          const hBig = runCell("aa111111-0000-4000-8000-000000000004", 5);
          assert.ok(hBig.includes('<pluto-tree-more'), hBig);
          assert.ok(hBig.includes('<p-k>45</p-k>'), hBig);
          console.log("LEAN_TREE_HTML_OK");
        })().catch((e) => { console.error(e); process.exit(1); });
        """)
        res = Snapshot._run_node_with_timeout(`$node $check_js`)
        if !res.ok
            @error "verify_html.cjs failed" res.stderr res.stdout
        end
        @test res.ok
        @test occursin("LEAN_TREE_HTML_OK", res.stdout)
    end
end

@testset "P0-2 & P0-4 & P0-8: shim fetch router, lazy observer, per-cell errors, & wiring" begin
    node = Snapshot._verifier_node()
    shim_src = read(joinpath(dirname(@__DIR__), "assets", "shim.js"), String)
    shim_full = replace(
        replace(shim_src, "//__BRIDGE_TAPE_JS__" => Snapshot.BRIDGE_TAPE_JS),
        "//__TREE_BODY_JS__" => read(joinpath(dirname(@__DIR__), "assets", "tree_body.js"), String),
    )

    mktempdir() do dir
        # Verify __snapshotFetchRouter ref-counting across 3 mount/dispose cycles (1 -> 2 -> 3)
        # AND lean zero-fetch hook + style ID deduplication in Node.
        js_path = joinpath(dir, "spa_router_test.cjs")
        write(js_path, """
        const assert = require('assert');
        const shimCode = $(JSON.json(shim_full));
        const baseFetch = async (url) => {
          const u = String(url);
          if (u.endsWith('report.json')) {
            return { ok: true, status: 200, json: async () => [{ id: 0, judgement: 'fallback', bonds: [], cells: [] }] };
          }
          return { ok: true, status: 200, json: async () => ({ fallback_warnings: true, groups: [] }) };
        };
        const docEl = { tagName: 'HTML', attributes: new Map(), isConnected: true };
        const headEls = [];
        const listeners = {};
        const makeEl = (tag) => ({
          tagName: tag.toUpperCase(), id: '', textContent: '', className: '',
          isConnected: true, dataset: {}, style: {}, children: [],
          attributes: new Map(),
          setAttribute(k, v) { this.attributes.set(k, v); },
          getAttribute(k) { return this.attributes.get(k) ?? null; },
          hasAttribute(k) { return this.attributes.has(k); },
          append(...xs) { this.children.push(...xs); },
          prepend(...xs) { this.children.unshift(...xs); },
          querySelector() { return null; },
          querySelectorAll() { return []; },
          closest() { return null; },
          remove() {},
        });
        const windowObj = {
          fetch: baseFetch,
          location: { protocol: 'http:', href: 'http://localhost/' },
          addEventListener(ev, fn) { (listeners[ev] ||= []).push(fn); },
        };
        const documentObj = {
          documentElement: docEl,
          head: { append(el) { headEls.push(el); } },
          currentScript: { src: 'http://localhost/x.islands/shim.js', hasAttribute: () => false, closest: () => null },
          getElementById(id) { return headEls.find((e) => e.id === id) ?? null; },
          createElement: makeEl,
          querySelector: () => null,
          querySelectorAll: () => [],
          addEventListener() {},
        };
        class FakeMutationObserver { observe() {} disconnect() {} }
        const runShim = (scriptAttrs, rootObj = null) => {
          listeners['therapy:router:before-swap'] = [];
          documentObj.currentScript = {
            src: 'http://localhost/x.islands/shim.js',
            hasAttribute: (k) => Boolean(scriptAttrs && scriptAttrs[k]),
            closest: () => rootObj,
          };
          eval(shimCode);
          return windowObj.__snapshotIslandRuntime;
        };

        (async () => {
          const prev = { window: globalThis.window, document: globalThis.document, MutationObserver: globalThis.MutationObserver, requestAnimationFrame: globalThis.requestAnimationFrame, cancelAnimationFrame: globalThis.cancelAnimationFrame };
          globalThis.window = windowObj;
          globalThis.document = documentObj;
          globalThis.MutationObserver = FakeMutationObserver;
          globalThis.requestAnimationFrame = () => 1;
          globalThis.cancelAnimationFrame = () => {};
          try {
            // 1. Lean fragment: ZERO window.fetch interception!
            const leanRoot = { isConnected: true, querySelector: () => null, querySelectorAll: () => [] };
            const rtLean = runShim({ 'data-therapy-rerun': 'blocking' }, leanRoot);
            assert.strictEqual(windowObj.fetch, baseFetch, "lean runtime must not hook window.fetch");
            rtLean.dispose();
            assert.strictEqual(windowObj.fetch, baseFetch);

            // 2. Classic / slider-server multi-instance mount 1 -> 2 -> 3, wait for decorate(), & out-of-order dispose restores baseFetch!
            windowObj.pluto_slider_server_url = 'http://localhost/slider';
            const r1 = { isConnected: true, querySelector: () => null, querySelectorAll: () => [] };
            const r2 = { isConnected: true, querySelector: () => null, querySelectorAll: () => [] };
            const r3 = { isConnected: true, querySelector: () => null, querySelectorAll: () => [] };
            const rt1 = runShim({}, r1);
            assert.notStrictEqual(windowObj.fetch, baseFetch);
            const rt2 = runShim({}, r2);
            const rt3 = runShim({}, r3);
            assert.strictEqual(windowObj.__snapshotFetchRouter.handlers.size, 3);
            await new Promise((r) => setTimeout(r, 500));
            assert.strictEqual(headEls.filter((e) => e.id === 'snapshot-card-css').length, 1, "style tag must be deduplicated across mounts");
            rt2.dispose();
            assert.strictEqual(windowObj.__snapshotFetchRouter.handlers.size, 2);
            assert.notStrictEqual(windowObj.fetch, baseFetch);
            rt1.dispose();
            rt3.dispose();
            assert.strictEqual(windowObj.fetch, baseFetch, "disposing all runtimes must restore original fetch");
            assert.strictEqual(windowObj.__snapshotFetchRouter, undefined);
            console.log("SPA_ROUTER_OK");
          } finally {
            Object.assign(globalThis, prev);
          }
        })().catch((e) => { console.error(e); process.exit(1); });
        """)
        res = Snapshot._run_node_with_timeout(`$node $js_path`)
        if !res.ok
            @error "spa_router_test.cjs failed" res.stderr res.stdout
        end
        @test res.ok
        @test occursin("SPA_ROUTER_OK", res.stdout)
    end

    # Browser E2E verifying P0-1, P0-2 (dirty groups + expanded tree preservation + per-cell error isolation & recovery),
    # and P0-8 (<style>-first wrapper, button click, empty number input -> no NaN crash)
    if HAS_NODE
        mktempdir() do dir
            nb_path = joinpath(dir, "runtime_p0.jl")
            write(nb_path, """
### A Pluto.jl notebook ###
# v0.20.24

using Markdown
using InteractiveUtils

macro bind(def, element)
    #! format: off
    return quote
        local el = \$(esc(element))
        global \$(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : missing
        el
    end
    #! format: on
end

# ╔═╡ cc111111-0000-4000-8000-000000000001
@bind a html"<input type=range min=-2 max=9 value=4>"

# ╔═╡ cc111111-0000-4000-8000-000000000002
Int(round(sqrt(Float64(coalesce(a, 4)))))

# ╔═╡ cc111111-0000-4000-8000-000000000003
coalesce(a, 4) * 10

# ╔═╡ cc111111-0000-4000-8000-000000000004
@bind b html"<input type=number value=3>"

# ╔═╡ cc111111-0000-4000-8000-000000000005
collect(Int64(1):Int64(5 + coalesce(b, 3)))

# ╔═╡ cc111111-0000-4000-8000-000000000006
@bind c html"<style>.sw-test{display:inline-block}</style><input type=range min=1 max=9 value=2>"

# ╔═╡ cc111111-0000-4000-8000-000000000007
coalesce(c, 2) * 100

# ╔═╡ Cell order:
# ╠═cc111111-0000-4000-8000-000000000001
# ╠═cc111111-0000-4000-8000-000000000002
# ╠═cc111111-0000-4000-8000-000000000003
# ╠═cc111111-0000-4000-8000-000000000004
# ╠═cc111111-0000-4000-8000-000000000005
# ╠═cc111111-0000-4000-8000-000000000006
# ╠═cc111111-0000-4000-8000-000000000007
""")
            out_dir = joinpath(dir, "out")
            export_notebook(nb_path; output_dir=out_dir, session, verify=false)
            pw_test = joinpath(dir, "e2e_runtime_p0.mjs")
            write(pw_test, """
            import http from 'node:http';
            import fs from 'node:fs';
            import path from 'node:path';
            import { createRequire } from 'node:module';
            const candidates = [
              process.env.PLAYWRIGHT_NODE_MODULES,
              $(JSON.json(joinpath(dirname(@__DIR__), "node_modules"))),
              $(JSON.json(joinpath(dirname(@__DIR__), "..", "Therapy.jl", "node_modules"))),
            ].filter(Boolean);
            let chromium = null;
            for (const c of candidates) {
              try { chromium = createRequire(c.endsWith('/') ? c : c + '/')('playwright').chromium; break; } catch {}
            }
            if (!chromium) process.exit(2);
            const MIME = { '.html':'text/html', '.js':'text/javascript', '.json':'application/json', '.wasm':'application/wasm' };
            const server = http.createServer((req, res) => {
              const f = path.join($(JSON.json(out_dir)), decodeURIComponent(new URL(req.url, 'http://localhost').pathname));
              if (!fs.existsSync(f) || !fs.statSync(f).isFile()) { res.writeHead(404).end(); return; }
              res.writeHead(200, { 'Content-Type': MIME[path.extname(f)] ?? 'application/octet-stream' });
              fs.createReadStream(f).pipe(res);
            });
            await new Promise((r) => server.listen(0, r));
            const browser = await chromium.launch();
            const page = await browser.newPage();
            const errs = [];
            page.on('pageerror', (e) => errs.push(String(e)));
            await page.goto('http://localhost:' + server.address().port + '/runtime_p0.html', { waitUntil: 'domcontentloaded' });
            await page.waitForSelector('#out-cc111111-0000-4000-8000-000000000005 pluto-tree', { timeout: 30000 });
            // Expand Group B tree
            await page.click('#out-cc111111-0000-4000-8000-000000000005 pluto-tree-prefix');
            const expandedBefore = await page.evaluate(() => !document.querySelector('#out-cc111111-0000-4000-8000-000000000005 pluto-tree').classList.contains('collapsed'));
            if (!expandedBefore) throw new Error('tree failed to expand');

            // Move Group A to -1 -> sqrt(-1) fails ONLY cell 2, cell 3 updates to -10, AND Group B tree stays expanded!
            await page.locator('bond[def="a"] input').evaluate((el) => { el.value = '-1'; el.dispatchEvent(new Event('input', { bubbles: true })); });
            await page.waitForFunction(() => document.querySelector('#out-cc111111-0000-4000-8000-000000000003')?.textContent?.trim() === '-10', null, { timeout: 15000 });
            const hasWarn = await page.locator('#out-cc111111-0000-4000-8000-000000000002 .pss-island-fallback-warning').count();
            if (hasWarn !== 1) throw new Error('per-cell failure warning missing');
            const expandedAfterA = await page.evaluate(() => !document.querySelector('#out-cc111111-0000-4000-8000-000000000005 pluto-tree').classList.contains('collapsed'));
            if (!expandedAfterA) throw new Error('moving unrelated group collapsed/wiped expanded tree DOM!');

            // Move Group A back to 9 -> cell 2 recovers and clears warning!
            await page.locator('bond[def="a"] input').evaluate((el) => { el.value = '9'; el.dispatchEvent(new Event('input', { bubbles: true })); });
            await page.waitForFunction(() => document.querySelector('#out-cc111111-0000-4000-8000-000000000002')?.textContent?.trim() === '3', null, { timeout: 15000 });
            if (await page.locator('#out-cc111111-0000-4000-8000-000000000002 .pss-island-fallback-warning').count() !== 0) {
              throw new Error('stale warning was not cleared after transient recovery');
            }

            // Clear number input to empty "" -> must NOT crash BigInt('NaN')!
            await page.locator('bond[def="b"] input').evaluate((el) => { el.value = ''; el.dispatchEvent(new Event('input', { bubbles: true })); });
            await page.waitForTimeout(400);
            // <style>-first widget must bind cleanly and update its output cell
            await page.locator('bond[def="c"] input').evaluate((el) => { el.value = '7'; el.dispatchEvent(new Event('input', { bubbles: true })); });
            await page.waitForFunction(() => document.querySelector('#out-cc111111-0000-4000-8000-000000000007')?.textContent?.trim() === '700', null, { timeout: 15000 });
            if (errs.length > 0) throw new Error('pageerror: ' + errs.join(' | '));
            await browser.close();
            server.close();
            console.log('E2E_RUNTIME_P0_OK');
            """)
            proc = run(ignorestatus(`$node $pw_test`))
            if proc.exitcode == 2
                @test_skip "playwright unavailable"
            else
                @test proc.exitcode == 0
            end
        end
    end
end

@testset "P0-3: RejectionError diagnostic classification & host path scrubbing" begin
    # Verify text scrubbing directly across Unix/Windows paths & internal symbols
    unix_users_prefix = "/" * "Users"
    home_users_prefix = "/" * "home"
    win_users_prefix = "C:\\" * "Users"
    scrubbed = Snapshot._scrub_diagnostic_text(
        "Verifier error #1: in Main.var\"##SnapshotCompile#287\"._snap_probe_1() @ $(unix_users_prefix)/alice/dev/Repo/nb.jl#==#11111111-2222-3333-4444-555555555555:42 and $(win_users_prefix)\\bob\\proj\\x.jl:9 and $(home_users_prefix)/runner/work/app.jl:7 @ ~/.julia/packages/WasmTarget/Egh8j/src/io.jl:76"
    )
    @test !occursin(unix_users_prefix * "/", scrubbed)
    @test !occursin(home_users_prefix * "/", scrubbed)
    @test !occursin(win_users_prefix, scrubbed)
    @test !occursin("alice", scrubbed)
    @test !occursin("bob", scrubbed)
    @test !occursin("runner", scrubbed)
    @test !occursin("~/", scrubbed)
    @test !occursin("_snap_probe_1", scrubbed)
    @test !occursin("SnapshotCompile#287", scrubbed)
    @test occursin("@ nb.jl#==#11111111-2222-3333-4444-555555555555:42", scrubbed)
    @test occursin("@ io.jl:76", scrubbed)

    # Synthetic RejectionError handling when WasmTarget defines RejectionError + Unported / ProgramError
    if isdefined(Snapshot._WT_MOD, :RejectionError) && isdefined(Snapshot._WT_MOD, :ProgramError)
        pe = Snapshot._WT_MOD.RejectionError(
            Snapshot._WT_MOD.ProgramError("duplicate export in $(unix_users_prefix)/tester/nb.jl:3"),
            "_snap_probe_2()",
        )
        diag = Snapshot.classify_compiler_error(pe)
        @test diag["kind"] == "programerror"
        @test diag["func"] === nothing
        @test !occursin(unix_users_prefix * "/", diag["construct"])
    end

    # Live notebook rejection through generate_wasm_islands -> report.json
    mktempdir() do dir
        diag_nb = joinpath(dir, "diag_scrub.jl")
        write(diag_nb, """
### A Pluto.jl notebook ###
# v0.20.24

using Markdown

macro bind(def, element)
    return :(global \$(esc(def)) = 1; \$(esc(element)))
end

# ╔═╡ d1000001-0000-4000-8000-000000000001
grab_bag(k::Int64) = Any[k, "ok"][1]

# ╔═╡ d1000002-0000-4000-8000-000000000002
@bind x html"<input type=range min=1 max=3 value=1>"

# ╔═╡ d1000003-0000-4000-8000-000000000003
string(grab_bag(Int64(x)))

# ╔═╡ Cell order:
# ╠═d1000001-0000-4000-8000-000000000001
# ╠═d1000002-0000-4000-8000-000000000002
# ╠═d1000003-0000-4000-8000-000000000003
""")
        nb_d = Pluto.SessionActions.open(session, diag_nb; run_async=false)
        st_d = Pluto.notebook_to_js(nb_d)
        out_d = joinpath(dir, "out")
        generate_wasm_islands(session, nb_d, st_d; output_dir=out_d, url_path="diag_scrub.jl", verify=false)
        rep_raw = read(joinpath(out_d, "diag_scrub.islands", "report.json"), String)
        @test !occursin("/" * "Users/", rep_raw)
        @test !occursin("/" * "home/", rep_raw)
        @test !occursin("_snap_probe_", rep_raw)
        rep = JSON.parse(rep_raw)
        cell_rep = only(rep[1]["cells"])
        @test haskey(cell_rep, "diag")
        @test cell_rep["diag"]["kind"] != "rejectionerror"
        Pluto.SessionActions.shutdown(session, nb_d; async=false)
    end
end

@testset "Pluto-grade Wasm diagnostic provenance, root-cause ranking, & line preview" begin
    # 1. `_parse_cell` & `_split_preamble_with_lines` preserve Pluto `#==#<uuid>` filenames and lines
    cell_u = Base.UUID("bb00000a-0000-4000-8000-00000000000a")
    c_helper = Pluto.Cell(cell_u, """
function grab_bag_total(j::Int64)
\titems = Any[j, 2.5, "three"]
\ttotal = 0
\tfor it in items
\t\ttotal += it isa String ? length(it) : it
\tend
\ttotal
end
""")
    ex_h = Snapshot._parse_cell(c_helper; notebook_path="/tmp/wasm_diagnostics.jl")
    @test ex_h !== nothing
    pre_h, body_h, lines_h = Snapshot._split_preamble_with_lines(ex_h, Set([:k]))
    @test length(pre_h) == 1
    @test isempty(body_h)
    @test isempty(lines_h)
    @test occursin("wasm_diagnostics.jl#==#bb00000a-0000-4000-8000-00000000000a", string(pre_h[1]))

    # 2. `_parse_trim_verifier_text` + `_pick_primary_diagnostic` ranks named helper root cause
    #    above outer anonymous `#2` cell wrapper, cascades, and Base stdlib frames (WasmTarget v0.8 format)
    sample_v08 = """
WasmTarget rejects _snap_probe_1(): outside the strict subset: Verifier error #1: unresolved call from statement string(grab_bag_total(k::Int64)::Any)::Any
Provenance (origin of abstract type):
  - stmt %4 :: Any originates at `grab_bag_total(k::Int64)::Any` (@ wasm_diagnostics.jl#==#bb00000b-0000-4000-8000-00000000000b:1)
  - callee `MethodInstance for grab_bag_total(::Int64)` returns Any via ReturnNode(s): (Any) at wasm_diagnostics.jl#==#bb00000a-0000-4000-8000-00000000000a:7
Stacktrace:
 [1] (::var"#2#3")(::Int64)
   @ wasm_diagnostics.jl#==#bb00000b-0000-4000-8000-00000000000b:1
 [2] _snap_probe_1()
   @ /Users/runner/Snapshot.jl/src/compile.jl:88

Verifier error #2 (cascading from #1): unresolved call from statement (%3::String * %5::Any)::Union{Missing, String}

Verifier error #3: unresolved call from statement Base.convert(NamedTuple, x::NamedTuple)::NamedTuple
Stacktrace:
 [1] push!(::Vector{Any}, ::NamedTuple)
   @ Base ./array.jl:1288
 [2] (::var"#2#3")(::Int64)
   @ wasm_diagnostics.jl#==#bb00000b-0000-4000-8000-00000000000b:1

Verifier error #4: unresolved call from statement (+)(total::Any, it::Any)::Any
Stacktrace:
 [1] grab_bag_total(j::Int64)
   @ wasm_diagnostics.jl#==#bb00000a-0000-4000-8000-00000000000a:5
 [2] (::var"#2#3")(::Int64)
   @ wasm_diagnostics.jl#==#bb00000b-0000-4000-8000-00000000000b:1
 [3] _snap_probe_1()
   @ /Users/runner/Snapshot.jl/src/compile.jl:88
"""
    parsed = Snapshot._parse_trim_verifier_text(sample_v08)
    @test length(parsed) == 4
    @test parsed[1]["index"] == 1
    @test !parsed[1]["cascading"]
    @test length(parsed[1]["provenance"]) == 2
    @test parsed[2]["cascading"] == true
    @test parsed[4]["func"] == "grab_bag_total"
    @test parsed[4]["cell"] == "bb00000a-0000-4000-8000-00000000000a"
    @test parsed[4]["line"] == 5

    primary = Snapshot._pick_primary_diagnostic(parsed, "bb00000b-0000-4000-8000-00000000000b")
    @test primary["func"] == "grab_bag_total"
    @test primary["cell"] == "bb00000a-0000-4000-8000-00000000000a"
    @test primary["line"] == 5
    @test occursin("(+)(total::Any, it::Any)::Any", primary["construct"])
    @test length(primary["stack"]) == 2
    @test primary["stack"][1]["sig"] == "grab_bag_total(j::Int64)"
    @test primary["stack"][2]["is_anon"] == true
    @test primary["stack"][2]["func"] === nothing

    # 3. Live end-to-end export of featured wasm_diagnostics.jl verifies helper provenance & LinePreview
    feat_diag = joinpath(@__DIR__, "notebooks", "featured", "wasm_diagnostics.jl")
    mktempdir() do dir
        diag_copy = joinpath(dir, "wasm_diagnostics.jl")
        cp(feat_diag, diag_copy)
        nb_wd = Pluto.SessionActions.open(session, diag_copy; run_async=false)
        st_wd = Pluto.notebook_to_js(nb_wd)
        Snapshot.generate_wasm_islands(session, nb_wd, st_wd; output_dir=dir, url_path="wasm_diagnostics.jl", verify=false)
        rep = JSON.parsefile(joinpath(dir, "wasm_diagnostics.islands", "report.json"))
        fb_group = only(filter(g -> g["judgement"] == "fallback", rep))
        cell_rep = only(fb_group["cells"])
        d = cell_rep["diag"]
        @test d["func"] == "grab_bag_total"
        @test d["cell"] == "bb00000a-0000-4000-8000-00000000000a"
        @test d["line"] == 5
        @test d["origin_label"] == "Other: line 5"
        @test occursin(": ", d["construct"])
        @test occursin("Any[", d["hint"])
        @test cell_rep["offending_line"] == 5
        @test occursin("total +=", cell_rep["offending_snippet"])
        @test occursin("function grab_bag_total", cell_rep["offending_code"])
        @test any(row -> row["line"] == 5 && row["active"] == true, cell_rep["context_lines"])
        @test length(d["call_chain"]) == 2
        @test d["call_chain"][1]["cell_label"] == "Other: line 5"
        @test d["call_chain"][2]["cell_label"] == "Local: line 1"
        @test !occursin("#2", JSON.json(d["call_chain"]))
        Pluto.SessionActions.shutdown(session, nb_wd; async=false)
    end

    # 4. Direct cell-local failure (no helper function) reports `Local: line N` without leaking `#2`
    mktempdir() do dir
        local_nb = joinpath(dir, "local_diag.jl")
        write(local_nb, """
### A Pluto.jl notebook ###
# v0.20.24

using Markdown

macro bind(def, element)
    return :(global \$(esc(def)) = 1; \$(esc(element)))
end

# ╔═╡ e1000001-0000-4000-8000-000000000001
@bind x html"<input type=range min=1 max=5 value=1>"

# ╔═╡ e1000002-0000-4000-8000-000000000002
begin
\tbag = Any[x, "hello"]
\tbag[1] + 1
end

# ╔═╡ Cell order:
# ╠═e1000001-0000-4000-8000-000000000001
# ╠═e1000002-0000-4000-8000-000000000002
""")
        nb_l = Pluto.SessionActions.open(session, local_nb; run_async=false)
        st_l = Pluto.notebook_to_js(nb_l)
        Snapshot.generate_wasm_islands(session, nb_l, st_l; output_dir=dir, url_path="local_diag.jl", verify=false)
        rep = JSON.parsefile(joinpath(dir, "local_diag.islands", "report.json"))
        cell_rep = only(rep[1]["cells"])
        d = cell_rep["diag"]
        @test d["cell"] == "e1000002-0000-4000-8000-000000000002"
        @test d["func"] === nothing
        @test startswith(d["origin_label"], "Local:")
        @test !haskey(cell_rep, "offending_code")
        @test !isempty(cell_rep["context_lines"])
        @test occursin("Any[", d["hint"])
        Pluto.SessionActions.shutdown(session, nb_l; async=false)
    end
end

@testset "P0-5: image/png PNG decoding, initial verification, & oracle verification" begin
    if HAS_NODE
        # Generate valid 2x2 RGBA PNG via Node zlib and test _decode_png_node + _verify_image_stream
        node = Snapshot._verifier_node()
        png_b64 = strip(read(`$node -e "
          const zlib = require('zlib');
          const w = 2, h = 2;
          const pixels = Buffer.from([
            0,  255,0,0,255,   0,255,0,255,
            0,  0,0,255,255,   10,20,30,255
          ]);
          const crc32 = (buf) => {
            let c = 0xffffffff;
            for (const b of buf) { c ^= b; for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0); }
            return (c ^ 0xffffffff) >>> 0;
          };
          const chunk = (type, data) => {
            const t = Buffer.from(type, 'ascii');
            const len = Buffer.alloc(4); len.writeUInt32BE(data.length, 0);
            const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(Buffer.concat([t, data])), 0);
            return Buffer.concat([len, t, data, crc]);
          };
          const ihdr = Buffer.alloc(13);
          ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 6;
          const png = Buffer.concat([
            Buffer.from([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]),
            chunk('IHDR', ihdr),
            chunk('IDAT', zlib.deflateSync(pixels)),
            chunk('IEND', Buffer.alloc(0))
          ]);
          console.log(png.toString('base64'));
        "`, String))
        png_bytes = Base64.base64decode(png_b64)
        decoded = Snapshot._decode_png_node(png_bytes)
        @test decoded !== nothing
        @test decoded.w == 2 && decoded.h == 2
        @test decoded.rgba == UInt8[255,0,0,255, 0,255,0,255, 0,0,255,255, 10,20,30,255]

        stream_ok = [
            Dict("op" => "ipx_begin", "args" => Any[2, 2]),
            Dict("op" => "ipx_push", "args" => Any[255, 0, 0, 255]),
            Dict("op" => "ipx_push", "args" => Any[0, 255, 0, 255]),
            Dict("op" => "ipx_push", "args" => Any[0, 0, 255, 255]),
            Dict("op" => "ipx_push", "args" => Any[10, 20, 30, 255]),
            Dict("op" => "ipx_blit", "args" => Any[0.0, 0.0, 2.0, 2.0]),
        ]
        @test Snapshot._verify_image_stream(decoded, stream_ok) === nothing

        stream_bad = deepcopy(stream_ok)
        stream_bad[3]["args"][2] = 123
        err = Snapshot._verify_image_stream(decoded, stream_bad)
        @test err !== nothing && occursin("pixel mismatch", err)

        # Compile an actual :island_img Wasm module with native Pluto image/png MIME
        # and run _verify_initial_bodies + differential_oracle on good & tampered PNGs!
        mktempdir() do dir
            nb_img_path = joinpath(dir, "img_island.jl")
            write(nb_img_path, """
### A Pluto.jl notebook ###
# v0.20.24

using Markdown

macro bind(def, element)
    return :(global \$(esc(def)) = 1; \$(esc(element)))
end

# ╔═╡ 51000001-0000-4000-8000-000000000001
begin
    struct PxRGB
        r::Float64
        g::Float64
        b::Float64
    end
    function _test_crc32(data::Vector{UInt8})
        c = UInt32(0xffffffff)
        for b in data
            c ⊻= UInt32(b)
            for _ in 1:8
                c = (c >> 1) ⊻ (isodd(c) ? UInt32(0xedb88320) : UInt32(0))
            end
        end
        return c ⊻ UInt32(0xffffffff)
    end
    function _test_adler32(data::Vector{UInt8})
        s1 = UInt32(1)
        s2 = UInt32(0)
        for b in data
            s1 = (s1 + UInt32(b)) % UInt32(65521)
            s2 = (s2 + s1) % UInt32(65521)
        end
        return (s2 << 16) | s1
    end
    function _write_png_chunk(io::IO, tag::String, payload::Vector{UInt8})
        write(io, hton(UInt32(length(payload))))
        tb = Vector{UInt8}(codeunits(tag))
        write(io, tb, payload)
        write(io, hton(_test_crc32(vcat(tb, payload))))
    end
    function Base.show(io::IO, ::MIME"image/png", m::Matrix{PxRGB})
        h, w = size(m)
        raw = UInt8[]
        for y in 1:h
            push!(raw, UInt8(0))
            for x in 1:w
                p = m[y, x]
                push!(raw,
                    UInt8(clamp(round(p.r * 255.0), 0.0, 255.0)),
                    UInt8(clamp(round(p.g * 255.0), 0.0, 255.0)),
                    UInt8(clamp(round(p.b * 255.0), 0.0, 255.0)),
                    UInt8(255))
            end
        end
        z = IOBuffer()
        write(z, UInt8[0x78, 0x01, 0x01])
        len = UInt16(length(raw))
        write(z, htol(len), htol(~len), raw, hton(_test_adler32(raw)))
        write(io, UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        ihdr = IOBuffer()
        write(ihdr, hton(UInt32(w)), hton(UInt32(h)), UInt8[8, 6, 0, 0, 0])
        _write_png_chunk(io, "IHDR", take!(ihdr))
        _write_png_chunk(io, "IDAT", take!(z))
        _write_png_chunk(io, "IEND", UInt8[])
    end
end

# ╔═╡ 51000002-0000-4000-8000-000000000002
@bind pscale html"<input type=range min=1 max=3 value=1>"

# ╔═╡ 51000003-0000-4000-8000-000000000003
[PxRGB(1.0, 0.0, 0.0) PxRGB(0.0, 1.0, 0.0);
 PxRGB(0.0, 0.0, 1.0) PxRGB(10.0 / 255.0, 20.0 / 255.0, (30.0 / 255.0) * Float64(coalesce(pscale, 1)))]

# ╔═╡ Cell order:
# ╠═51000001-0000-4000-8000-000000000001
# ╠═51000002-0000-4000-8000-000000000002
# ╠═51000003-0000-4000-8000-000000000003
""")
            nb_i = Pluto.SessionActions.open(session, nb_img_path; run_async=false)
            st_i = Pluto.notebook_to_js(nb_i)
            cid_img = "51000003-0000-4000-8000-000000000003"
            conns_i = bound_variable_connections_graph(session, nb_i)
            g_i = only(extract_groups(session, nb_i; connections=conns_i, original_state=st_i))
            @test g_i.ok
            @test g_i.cell_plans[1].mime == "image/png"
            cr_i = haskey(st_i["cell_results"], cid_img) ? st_i["cell_results"][cid_img] : st_i["cell_results"][Base.UUID(cid_img)]
            init_bodies_i = Dict{String,Any}(cid_img => cr_i["output"]["body"])
            @test init_bodies_i[cid_img] isa AbstractVector{UInt8}
            init_ok = compile_group(g_i; initial_bodies=init_bodies_i, verify_node=true)
            @test init_ok.ok
            @test isempty(init_ok.cell_failures)
            @test init_ok.canvas_fonts === nothing

            # Tampered PNG bytes MUST fail initial-body verification!
            tampered_png_b64 = strip(read(`$node -e "
              const zlib = require('zlib');
              const pixels = Buffer.from([0, 1,2,3,255, 0,0,0,255, 0, 0,0,0,255, 0,0,0,255]);
              const crc32 = (buf) => { let c = 0xffffffff; for (const b of buf) { c ^= b; for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0); } return (c ^ 0xffffffff) >>> 0; };
              const chunk = (type, data) => { const t = Buffer.from(type, 'ascii'); const len = Buffer.alloc(4); len.writeUInt32BE(data.length, 0); const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(Buffer.concat([t, data])), 0); return Buffer.concat([len, t, data, crc]); };
              const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(2, 0); ihdr.writeUInt32BE(2, 4); ihdr[8] = 8; ihdr[9] = 6;
              console.log(Buffer.concat([Buffer.from([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]), chunk('IHDR', ihdr), chunk('IDAT', zlib.deflateSync(pixels)), chunk('IEND', Buffer.alloc(0))]).toString('base64'));
            "`, String))
            bad_img = compile_group(g_i; initial_bodies=Dict{String,Any}(cid_img => Base64.base64decode(tampered_png_b64)), verify_node=true)
            @test !bad_img.ok
            @test length(bad_img.cell_failures) == 1

            # differential_oracle across native PNG outputs & optimize=:size size check
            unopt_img = compile_group(g_i; optimize=false, verify_node=false)
            @test length(init_ok.bytes) <= length(unopt_img.bytes)
            or_ok = differential_oracle(session, nb_i, st_i, conns_i, g_i, init_ok; samples=3)
            @test or_ok.ok && isempty(or_ok.failed_cells) && or_ok.samples_run == 3
            Pluto.SessionActions.shutdown(session, nb_i; async=false)
        end
    end
end

@testset "P0-6 & Tier 1: orphan purge, shared fonts, cache restore, optimize=:size, & single_file JSON" begin
    mktempdir() do dir
        assets_dir = joinpath(dir, "nb.islands")
        mkpath(assets_dir)
        write(joinpath(assets_dir, "group_99.wasm"), b"STALE")
        write(joinpath(assets_dir, "fonts.json"), b"OLD")

        img_island = Snapshot.CompiledIsland(;
            bond_names=[:a], arg_types=[Int64], initial_values=Any[1],
            bytes=UInt8[0x00, 0x61, 0x73, 0x6d],
            cells=[(cell_id="c1", export_name="f1", kind="canvas", desc=Dict("w" => 2, "h" => 2))],
            ok=true, arg_descs=Any[Dict("k" => "int", "w" => 64)],
            canvas_glue=Snapshot.IMG_GLUE_JS, canvas_fonts=nothing)
        shared_glue = "const canvas2d_imports = () => ({}); const canvas2d_load_fonts = async () => {};"
        makie_fonts = "[{\"family\":\"TestFont\",\"url\":\"data:font/woff2;base64,AAAA\"}]"
        makie_1 = Snapshot.CompiledIsland(;
            bond_names=[:b], arg_types=[Int64], initial_values=Any[1],
            bytes=UInt8[0x00, 0x61, 0x73, 0x6d],
            cells=[(cell_id="c2", export_name="f2", kind="canvas", desc=Dict("w" => 10, "h" => 10))],
            ok=true, arg_descs=Any[Dict("k" => "int", "w" => 64)],
            canvas_glue=shared_glue, canvas_fonts=makie_fonts)
        makie_2 = Snapshot.CompiledIsland(;
            bond_names=[:c], arg_types=[Int64], initial_values=Any[2],
            bytes=UInt8[0x00, 0x61, 0x73, 0x6d],
            cells=[(cell_id="c3", export_name="f3", kind="canvas", desc=Dict("w" => 10, "h" => 10))],
            ok=true, arg_descs=Any[Dict("k" => "int", "w" => 64)],
            canvas_glue=shared_glue, canvas_fonts=makie_fonts)

        shared_path = joinpath(dir, "shared-fonts.json")
        write_island_assets(assets_dir, [img_island, makie_1, makie_2]; shared_fonts_path=shared_path)
        @test !isfile(joinpath(assets_dir, "group_99.wasm"))
        @test !isfile(joinpath(assets_dir, "fonts.json"))
        @test isfile(shared_path)
        @test read(shared_path, String) == makie_fonts
        man = JSON.parsefile(joinpath(assets_dir, "islands.json"))
        @test man["fonts_url"] == "../shared-fonts.json"
        @test man["canvas_glue"] == shared_glue
        @test man["groups"][1]["canvas_glue"] !== nothing   # IMG_GLUE_JS kept on group 0
        @test man["groups"][2]["canvas_glue"] === nothing   # shared_glue hoisted
        @test man["groups"][3]["canvas_glue"] === nothing
        @test all(g -> g["canvas_fonts"] === nothing, man["groups"])

        # Default shared_fonts_path=nothing emits local fonts.json once
        local_dir = joinpath(dir, "local.islands")
        write_island_assets(local_dir, [img_island, makie_1, makie_2])
        @test isfile(joinpath(local_dir, "fonts.json"))
        man2 = JSON.parsefile(joinpath(local_dir, "islands.json"))
        @test man2["fonts_url"] == "fonts.json"

        # Cache store/restore preserves shared_fonts_path into a fresh output directory!
        cache_dir = joinpath(dir, "cache")
        out_orig = joinpath(dir, "exp1")
        mkpath(out_orig)
        write(joinpath(out_orig, "nb.html"), "<html></html>")
        exp1_islands = joinpath(out_orig, "nb.islands")
        write_island_assets(exp1_islands, [img_island, makie_1]; shared_fonts_path=joinpath(out_orig, "coll-fonts.json"))
        Snapshot.store_cached_export(cache_dir, "key1", out_orig, "nb"; shared_fonts_path=joinpath(out_orig, "coll-fonts.json"))

        out_fresh = joinpath(dir, "exp_fresh")
        restored_fonts = joinpath(out_fresh, "coll-fonts.json")
        Snapshot.restore_cached_export(cache_dir, "key1", out_fresh, "nb"; shared_fonts_path=restored_fonts)
        @test isfile(restored_fonts)
        @test read(restored_fonts, String) == makie_fonts

        # single_file whitelist excludes coverage.json & orphan .wasm
        write(joinpath(out_orig, "nb.html"), "<head><script data-therapy-rerun=\"blocking\" src=\"nb.islands/shim.js\"></script></head>")
        write(joinpath(exp1_islands, "coverage.json"), "{\"cells\":{}}")
        write(joinpath(exp1_islands, "group_99.wasm"), b"ORPHAN")
        inlined = Snapshot._inline_island_assets(read(joinpath(out_orig, "nb.html"), String), out_orig, "nb.islands")
        @test occursin("<script type=\"application/json\" id=\"snapshot-embedded-assets\">", inlined)
        @test !occursin("coverage.json", inlined)
        @test !occursin("group_99.wasm", inlined)
    end
end

@testset "P0-7: bounded collection & verifier timeout" begin
    v = Snapshot._bounded_collect(1:10_000_000, 100)
    @test length(v) == 100
    @test v[1] == 1 && v[end] == 10_000_000

    # Infinite generator safety
    inf = Snapshot._bounded_collect(Iterators.repeated(42), 50)
    @test length(inf) == 50 && all(==(42), inf)

    node = Snapshot._verifier_node()
    t0 = time()
    res = Snapshot._run_node_with_timeout(`$node -e "setTimeout(()=>{}, 60000)"`; timeout=0.35)
    elapsed = time() - t0
    @test !res.ok
    @test res.timed_out
    @test occursin("timed out", res.stderr)
    @test elapsed < 5.0
end

@testset "W13 & exporter hardening: escapes, quoted attrs, ToC dark themes, & URL encoding" begin
    # Backslash-escaped dollars + nested parens inside strings/chars/comments
    ex_s = raw"price is \$5 and \$(not_interp) plus $(foo(\")\") + 1)"
    # Use triple-quoted or valid inner char literal
    ex_s2 = "price is \\\$5 and \\\$(bad) plus \$(foo(')')) and \$(bar(\"a)b\", # comment )\n 2))"
    slots = Expr[]
    sent, _ = Snapshot._sentinelize_interpolations(ex_s2; slots)
    @test length(slots) == 2
    @test occursin("\\\$5", sent)
    @test occursin("\\\$(bad)", sent)
    @test occursin("$(Snapshot._SLOT)1QQ", sent)
    @test occursin("$(Snapshot._SLOT)2QQ", sent)

    # Multiple nested md"..." literals in one interpolation
    slots2 = Expr[]
    rewritten = Snapshot._nested_md_resentinelize("pair(md\"a \$x\", md\"b \$y\")", _ -> true, slots2)
    @test length(slots2) == 2
    @test occursin("$(Snapshot._SLOT)1QQ", rewritten)
    @test occursin("$(Snapshot._SLOT)2QQ", rewritten)

    # _plain_body escapes & _split_preamble flattening of semicolon (:toplevel) / trailing Symbol cells
    @test Snapshot._plain_body("a\nb\tc\rd\"\\\$z") == repr("a\nb\tc\rd\"\\\$z")
    ex_top = Base.Meta.parseall("helper(t) = t * 2;\nhelper")
    @test ex_top.head === :toplevel
    spre, sbody = Snapshot._split_preamble(ex_top, Set([:x]))
    @test length(spre) == 1 && all(e -> !(e isa Expr && e.head === :toplevel), spre)
    @test :helper in sbody && Expr[] isa Vector{Expr} && all(x -> x isa Expr, filter(x -> x isa Expr, sbody))

    # Widget HTML introspection: quoted spaces, <option> text, selected-after-value, <textarea>, radio groups, unbounded number, step<=0
    sel1 = Snapshot._introspect_select("<select><option value=\"two words\">label</option><option value=\"chosen\" selected>C</option><option>Plain Text</option></select>")
    @test sel1 !== nothing
    @test sel1.initial == "chosen"
    @test sel1.domain == ["two words", "chosen", "Plain Text"]

    ta1 = Snapshot._introspect_textarea("<textarea rows='3'>hello\nworld</textarea>")
    @test ta1 !== nothing && ta1.initial == "hello\nworld"

    num_unb = Snapshot._introspect_input_tag("<input type='number' value='7'>")
    @test num_unb !== nothing && num_unb.initial == 7 && length(num_unb.domain) >= 4
    @test Snapshot._introspect_input_tag("<input type='range' min='1' max='5' step='0'>") === nothing
    @test Snapshot._introspect_input_tag("<input type='range' min='1' max='5' step='-1'>") === nothing

    mix = Snapshot._introspect_widget_html("""
      <form>
        <input type="radio" name="grp" value="opt1">
        <input type="radio" name="grp" value="opt2" checked>
        <input type="range" min="1" max="4" value="2">
        <input type="submit" value="Apply">
      </form>
    """)
    @test mix !== nothing && mix.initial == Any["opt2", 2]

    # Exporter security & CSS fixes: HTML-escaped title, URL-encoded islands_dirname, --pl-mono removed, dark ToC themes, no CLASSIC_THEMES_CSS duplication in fragments
    @test occursin("src=\"./my%20nb%20%231.islands/shim.js\"", inject_islands_script("<html><head></head><body></body></html>", "my nb #1.islands"))
    nb_toc = Pluto.SessionActions.open(session, TOC_SCROLL; run_async=false)
    toc_frag = Snapshot.generate_therapy_html(nb_toc, mktempdir(), "evil <title>&", "dir with #hash.islands"; fragment=true)
    @test !occursin("--pl-mono", toc_frag)
    @test occursin("[data-theme=\"dracula\"]", toc_frag)
    @test count("--color-base-100: #28293b", replace(toc_frag, ":root[data-theme=\"fun-light\"]" => ":root[data-theme=\"fun-light\"]")) <= 1
    @test occursin("dir%20with%20%23hash.islands/shim.js", toc_frag)
    toc_standalone = Snapshot.generate_therapy_html(nb_toc, mktempdir(), "a < b & c", nothing)
    @test occursin("<title>a &lt; b &amp; c</title>", toc_standalone)
    # Static WasmMakie single-figure font hoisting into shared_fonts_path
    font_dir = mktempdir()
    shared_fp = joinpath(font_dir, "shared-makie-fonts.json")
    big_faces = "[{\"family\":\"TeX Gyre Heros\",\"data\":\"" * repeat("A", 5000) * "\"}]"
    nb_toc_first = nb_toc.cells_dict[first(nb_toc.cell_order)]
    orig_output = nb_toc_first.output
    try
        nb_toc_first.output = Pluto.CellOutput(;
            body="<canvas></canvas><script>canvas2d_load_fonts($(big_faces)).then(__draw);</script>",
            mime=MIME("text/html"),
        )
        h_std = Snapshot.generate_therapy_html(nb_toc, font_dir, "f_test", nothing; shared_fonts_path=shared_fp)
        @test isfile(shared_fp)
        @test read(shared_fp, String) == big_faces
        @test !occursin(repeat("A", 5000), h_std)
        @test occursin("window.__snapLoadSharedFonts(canvas2d_load_fonts)", h_std)
        @test occursin("\"shared-makie-fonts.json\"", h_std)
        h_frg = Snapshot.generate_therapy_html(nb_toc, font_dir, "f_test", nothing;
            fragment=true, assets_base="__BASE__", shared_fonts_path=shared_fp)
        @test !occursin(repeat("A", 5000), h_frg)
        @test occursin("\"__BASE__/shared-makie-fonts.json\"", h_frg)
    finally
        nb_toc_first.output = orig_output
    end
    Pluto.SessionActions.shutdown(session, nb_toc; async=false)
end

@testset "floating-point oracle tolerance (#63)" begin
    # Exact example from GitHub issue #63 (V8 Math.* vs OpenLibm ULP drift)
    @test Snapshot._body_match("2.7993178177185793", "2.7993178177185802")
    @test !Snapshot._body_match("2.7993178177185793", "2.7993178177185802"; rtol=0.0, atol=0.0)
    @test !Snapshot._body_match("2.7993178177185793", "2.8010000000000000")

    # Near-zero cancellation (e.g. sin(pi) vs 0.0) and signed zero
    @test Snapshot._body_match("1.2246467991473532e-16", "0.0")
    @test Snapshot._body_match("-0.0", "0.0")
    @test Snapshot._body_match(NaN, NaN)
    @test Snapshot._body_match(Inf, Inf)
    @test !Snapshot._body_match(Inf, -Inf)
    @test !Snapshot._body_match(NaN, 0.0)

    # Embedded floats in Markdown/HTML, SVG paths, and Pluto treeview structures
    @test Snapshot._body_match(
        "<div class=\"markdown\"><p>y = 2.7993178177185793</p></div>",
        "<div class=\"markdown\"><p>y = 2.7993178177185802</p></div>",
    )
    @test Snapshot._body_match(
        "<polyline points=\"0.0,1.2345678901234567 10.0,-1.22e-16\"/>",
        "<polyline points=\"0.0,1.2345678901234572 10.0,0.0\"/>",
    )
    @test Snapshot._body_match(
        Dict("prefix" => "Vector{Float64}", "elements" => Any[[1, Any["2.7993178177185793", "text/plain"]]]),
        Dict("prefix" => "Vector{Float64}", "elements" => Any[[1, Any["2.7993178177185802", "text/plain"]]]),
    )
    @test Snapshot._body_match("1.0000000f0", "1.00000001f0")
    @test !Snapshot._body_match("1.0f0", "1.0")

    # Strict exact checks for non-float data: integers, versions, booleans, Int vs Float
    @test !Snapshot._body_match("42", "43")
    @test !Snapshot._body_match("0.4.0", "0.4.1")
    @test !Snapshot._body_match("v0.4.0", "v0.4.1")
    @test !Snapshot._body_match("0", "0.0")
    @test !Snapshot._body_match(true, 1.0)
    @test !Snapshot._body_match(10^16 + 1, 10^16 + 2)

    # Canvas command stream tolerance (WasmMakie coordinates + float tick labels)
    host_stream = Any[
        Dict("op" => "lineTo", "args" => Any[241.38491029384756, 88.12345678901234]),
        Dict("op" => "fillText", "args" => Any["2.7993178177185802", 12.0, 24.0]),
    ]
    wasm_stream = Any[
        Dict("op" => "lineTo", "args" => Any[241.3849102938476, 88.12345678901238]),
        Dict("op" => "fillText", "args" => Any["2.7993178177185793", 12.0, 24.0]),
    ]
    bad_stream = Any[
        Dict("op" => "lineTo", "args" => Any[245.0, 88.12345678901234]),
        Dict("op" => "fillText", "args" => Any["2.7993178177185793", 12.0, 24.0]),
    ]
    @test Snapshot._stream_match(host_stream, wasm_stream)
    @test !Snapshot._stream_match(host_stream, wasm_stream; rtol=0.0, atol=0.0)
    @test !Snapshot._stream_match(host_stream, bad_stream)
    @test Snapshot._stream_diff_at(host_stream, bad_stream) == 1

    # Direct image/png pixel stream: +/-1 LSB quantization tolerance when enabled, exact when 0
    png_info = (w=1, h=1, rgba=UInt8[128, 64, 32, 255])
    stream_off1 = Any[
        Dict("op" => "ipx_begin", "args" => Any[1, 1]),
        Dict("op" => "ipx_push", "args" => Any[127, 64, 33, 255]),
        Dict("op" => "ipx_blit", "args" => Any[]),
    ]
    stream_off2 = Any[
        Dict("op" => "ipx_begin", "args" => Any[1, 1]),
        Dict("op" => "ipx_push", "args" => Any[126, 64, 32, 255]),
        Dict("op" => "ipx_blit", "args" => Any[]),
    ]
    @test Snapshot._verify_image_stream(png_info, stream_off1; max_channel_diff=1) === nothing
    @test Snapshot._verify_image_stream(png_info, stream_off1; max_channel_diff=0) !== nothing
    @test Snapshot._verify_image_stream(png_info, stream_off2; max_channel_diff=1) !== nothing

    # oracle_tol validation and cache key invalidation
    @test Snapshot._resolve_oracle_tol() == (rtol=Snapshot.DEFAULT_ORACLE_RTOL, atol=Snapshot.DEFAULT_ORACLE_ATOL)
    @test Snapshot._resolve_oracle_tol(; oracle_tol=1e-6) == (rtol=1e-6, atol=1e-6)
    @test Snapshot._resolve_oracle_tol(; oracle_tol=0) == (rtol=0.0, atol=0.0)
    @test_throws ArgumentError Snapshot._resolve_oracle_tol(; oracle_rtol=-1e-8)
    @test_throws ArgumentError Snapshot._resolve_oracle_tol(; oracle_atol=NaN)
    @test_throws ArgumentError Snapshot._resolve_oracle_tol(; oracle_tol=Inf)
    k_def = notebook_export_cache_key(DEMO)
    k_strict = notebook_export_cache_key(DEMO; oracle_tol=0)
    k_loose = notebook_export_cache_key(DEMO; oracle_tol=1e-4)
    @test k_def != k_strict
    @test k_def != k_loose
    @test k_strict != k_loose
end

println("SNAPSHOT TESTS DONE")
