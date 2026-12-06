# exporter.jl — the two-level public API.
#
#   export_notebook(path; ...)            — run a notebook in Pluto, write the
#       classic static HTML export PLUS wasm islands. Self-contained: the HTML
#       writer is absorbed from PlutoSliderServer's generate_static_export and
#       uses only Pluto APIs.
#
#   generate_wasm_islands(session, notebook, original_state; ...) — the
#       integrator hook: given an already-RUNNING notebook, extract bond
#       groups, compile + verify islands, write `<name>.islands/` assets, and
#       return the directory basename for HTML injection. This is what a
#       slider-server-style exporter (e.g. the PlutoSliderServer fork) calls.

import Pluto: without_pluto_file_extension
using Base64: base64encode

struct InvalidFallbackBondSelection <: Exception
    message::String
end
Base.showerror(io::IO, e::InvalidFallbackBondSelection) = print(io, e.message)

function _normalize_fallback_bonds(value)::Set{Symbol}
    values = value isa Union{Symbol,AbstractString} ? (value,) :
             value isa Union{Tuple,AbstractVector,AbstractSet} ? value :
             throw(InvalidFallbackBondSelection(
                 "force_fallback_bonds must be a Symbol/String or a collection of them"))
    all(v -> v isa Union{Symbol,AbstractString}, values) ||
        throw(InvalidFallbackBondSelection(
            "force_fallback_bonds must contain only Symbol/String names"))
    Set(Symbol(v) for v in values)
end

"""
    generate_wasm_islands(session, notebook, original_state;
                          output_dir, url_path,
                          verify=true, oracle_samples=5,
                          max_wasm_size_per_group=5_000_000,
                          fallback_warnings=true,
                          force_fallback_bonds=(),
                          shared_fonts_path=nothing,
                          optimize=:size,
                          env_dir=nothing) -> Union{Nothing,String}

Compile every bond group of a running Pluto notebook to WasmGC islands
(per-cell granularity, Node 24 verified, differential-oracle checked) and write
the `<name>.islands/` asset directory. Returns the directory basename, or
`nothing` when the notebook has no bond groups (the report and warning shim are
still written whenever bond groups exist).

Options:
- `verify`: run bundled Node 24 initial-body verification and `differential_oracle`.
- `oracle_samples`: number of sampled bond combinations checked per group.
- `max_wasm_size_per_group`: byte budget above which a compiled group falls back.
- `fallback_warnings`: emit warning UI on static fallback cells (set `false` when
  a live or precomputed slider-server backend handles fallback groups).
- `force_fallback_bonds`: collection of `Symbol`/`String` `@bind` names forced to
  static fallback along with their co-dependent groups.
- `shared_fonts_path`: optional shared font JSON path across a collection of exports.
- `optimize`: `:size` (default, `-Os`), `:Oz`, `:O2`, `:speed` (`-O3`), `:debug`
  (unoptimized with debug/name sections preserved when supported), or `false`.
- `env_dir`: optional active package environment path for notebook imports.
"""
function generate_wasm_islands(
    session::Pluto.ServerSession,
    notebook::Pluto.Notebook,
    original_state::Dict;
    output_dir::AbstractString,
    url_path::AbstractString,
    verify::Bool=true,
    oracle_samples::Integer=5,
    oracle_rtol::Real=DEFAULT_ORACLE_RTOL,
    oracle_atol::Real=DEFAULT_ORACLE_ATOL,
    oracle_tol::Union{Nothing,Real}=nothing,
    max_wasm_size_per_group::Integer=5_000_000,
    fallback_warnings::Bool=true,
    force_fallback_bonds=(),
    shared_fonts_path::Union{Nothing,AbstractString}=nothing,
    optimize=:size,
    # notebooks using the Pkg.activate escape hatch (nbpkg disabled, e.g. for
    # unregistered packages like WasmMakie) have no nbpkg env to detect --
    # callers pass the activated env here. With in-process workspaces the env
    # must also REMAIN active while this runs: Pluto re-evals the notebook's
    # `using`s in each fresh workspace module the oracle's bond re-runs create.
    env_dir::Union{Nothing,String}=nothing,
)::Union{Nothing,String}
    connections = bound_variable_connections_graph(session, notebook)
    configured = _normalize_fallback_bonds(force_fallback_bonds)
    components = sort(filter(!isempty, _bond_components(connections));
                      by=g -> string(sort(g)))
    known_bonds = Set(Iterators.flatten(components))
    unknown = sort!(collect(setdiff(configured, known_bonds)); by=string)
    isempty(unknown) || throw(InvalidFallbackBondSelection(
        "force_fallback_bonds contains unknown @bind name(s): " *
        join(string.(unknown), ", ")))
    isempty(components) && return nothing

    configured_components = [sort(c) for c in components if !isdisjoint(configured, Set(c))]
    active_components = [sort(c) for c in components if isdisjoint(configured, Set(c))]
    active_bonds = Set(Iterators.flatten(active_components))
    active_connections = Dict(
        n => Symbol[v for v in get(connections, n, Symbol[]) if v in active_bonds]
        for n in active_bonds)

    nb_env_dir = env_dir !== nothing ? env_dir :
        notebook.nbpkg_ctx === nothing ? nothing :
        try Pluto.PkgCompat.env_dir(notebook.nbpkg_ctx) catch; nothing end
    extracted = isempty(active_components) ? ExtractedGroup[] :
        extract_groups(session, notebook; connections=active_connections, original_state,
            env_dir=nb_env_dir)
    extracted_by_bonds = Dict(Tuple(g.bond_names) => g for g in extracted)
    configured_keys = Set(Tuple(c) for c in configured_components)
    groups = ExtractedGroup[
        Tuple(sort(c)) in configured_keys ? ExtractedGroup(;
            bond_names=sort(c), arg_types=DataType[], initial_values=Any[],
            preamble=Expr[], cell_plans=CellPlan[], ok=false,
            reasons=["configured fallback (matched " *
                join(("@bind " * string(n) for n in sort(collect(intersect(configured, Set(c))))), ", ") *
                "); island inference intentionally skipped"]) :
            extracted_by_bonds[Tuple(sort(c))]
        for c in components
    ]

    # original output bodies -- String for text mimes, Dict for tree+object, Vector{UInt8} for image/png
    initial_bodies = Dict{String,Any}()
    for (id, cr) in original_state["cell_results"]
        body = try
            cr["output"]["body"]
        catch
            nothing
        end
        (body isa String || body isa AbstractDict || body isa AbstractVector{UInt8}) &&
            (initial_bodies[string(id)] = body)
    end

    islands = CompiledIsland[]
    all_islands = CompiledIsland[]   # per-group, shipped or not (state refresh)
    report = []   # the judgement record, one entry per group
    for g in groups
        configured_fallback = Tuple(g.bond_names) in configured_keys
        island = if configured_fallback
            CompiledIsland(; bond_names=g.bond_names, arg_types=DataType[],
                initial_values=Any[], bytes=UInt8[], cells=[], ok=false,
                reasons=g.reasons)
        else
            compile_group(g;
                env_dir=nb_env_dir,
                # missing-initial groups: original bodies are missing-tainted and
                # not reproducible — skip initial-body check, the oracle covers them
                initial_bodies=g.synthetic_initials ? nothing : initial_bodies,
                verify_node=verify,
                oracle_rtol,
                oracle_atol,
                oracle_tol,
                optimize)
        end
        if island.ok && length(island.bytes) > max_wasm_size_per_group
            island = CompiledIsland(;
                bond_names=island.bond_names, arg_types=island.arg_types,
                initial_values=island.initial_values, bytes=UInt8[], cells=[],
                ok=false,
                reasons=["wasm size $(length(island.bytes)) exceeds max_wasm_size_per_group"])
        end

        oracle = nothing
        if island.ok && verify
            oracle = differential_oracle(
                session, notebook, original_state, connections, g, island;
                samples=oracle_samples, rtol=oracle_rtol, atol=oracle_atol, oracle_tol)
            if oracle.mismatch !== nothing
                # global oracle failure → whole group degrades
                island = CompiledIsland(;
                    bond_names=island.bond_names, arg_types=island.arg_types,
                    initial_values=island.initial_values, bytes=UInt8[], cells=[],
                    ok=false, reasons=["differential oracle: $(oracle.mismatch)"],
                    cell_failures=island.cell_failures)
            elseif !isempty(oracle.failed_cells)
                # per-cell mismatches → exclude exactly those cells
                island = exclude_cells(island, oracle.failed_cells)
                if isempty(island.cells)
                    island = CompiledIsland(;
                        bond_names=island.bond_names, arg_types=island.arg_types,
                        initial_values=island.initial_values, bytes=UInt8[], cells=[],
                        ok=false, reasons=["no cells survived the differential oracle"],
                        cell_failures=island.cell_failures)
                end
            end
        end

        ship = island.ok && !isempty(island.cells)

        # per-cell record: surviving cells (ok), per-cell failures (reasons),
        # and — for group-level failures — every dependent cell inherits the
        # group reasons. The shim decorates exactly the ok=false entries.
        dependent_cell_ids = [string(c.cell_id) for c in _dependent_cells(notebook.topology, g.bond_names)]
        explicit = Dict{String,Any}()
        for c in island.cells
            explicit[c.cell_id] = Dict("id" => c.cell_id, "ok" => true)
        end
        _cell_code(id) = begin
            u = tryparse(Base.UUID, String(id))
            u === nothing && return nothing
            c = get(notebook.cells_dict, u, nothing)
            c === nothing ? nothing : c.code
        end
        _context_lines_for(src::AbstractString, active_line::Union{Nothing,Int}) = begin
            clines = split(replace(String(src), "\r\n" => "\n"), '\n')
            total = length(clines)
            if active_line !== nothing && 1 <= active_line <= total
                lo = max(1, active_line - 2)
                hi = min(total, active_line + 2)
                return [Dict{String,Any}(
                    "line" => i,
                    "text" => String(clines[i]),
                    "active" => (i == active_line),
                ) for i in lo:hi]
            elseif total <= 8
                return [Dict{String,Any}(
                    "line" => i,
                    "text" => String(clines[i]),
                    "active" => false,
                ) for i in 1:total]
            end
            return Dict{String,Any}[]
        end
        _frame_label(fr::AbstractDict, target_id::AbstractString) = begin
            fc = get(fr, "cell", nothing)
            fl = get(fr, "line", nothing)
            if fc !== nothing
                prefix = lowercase(String(fc)) == lowercase(String(target_id)) ? "Local" : "Other"
                return fl isa Integer && fl > 0 ? "$(prefix): line $(fl)" : prefix
            end
            loc = get(fr, "loc", nothing)
            return loc === nothing ? nothing : String(loc)
        end
        for cf in island.cell_failures
            rec = Dict{String,Any}("id" => cf.cell_id, "ok" => false, "reasons" => cf.reasons)
            # Enrich structured WasmTarget diagnostic with Pluto-style provenance:
            # cell UUID resolution, `Local: line N` / `Other: line N` stack labels,
            # inline `±2` source preview lines, and an actionable fix hint.
            if cf.diag !== nothing
                diag = deepcopy(cf.diag)
                code = _cell_code(cf.cell_id)
                code !== nothing && (rec["code"] = code)

                oc = get(diag, "cell", nothing)
                fn = get(diag, "func", nothing)
                # Fallback: if TrimVerifier dropped the filename, resolve the defining
                # cell of a named user helper from Pluto's dependency topology.
                if oc === nothing && fn isa AbstractString && !isempty(fn) && !_is_anonymous_func(fn)
                    def_sym = Symbol(last(split(String(fn), '.')))
                    def_cells = PlutoDependencyExplorer.where_assigned(notebook.topology, Set([def_sym]))
                    if !isempty(def_cells)
                        oc = string(first(def_cells).cell_id)
                        diag["cell"] = oc
                    end
                end

                # Label each stack frame Pluto-style (`Local: line N` / `Other: line N`)
                stack = get(diag, "stack", Any[])
                if stack isa AbstractVector
                    call_chain = Dict{String,Any}[]
                    for fr in stack
                        fr isa AbstractDict || continue
                        lbl = _frame_label(fr, cf.cell_id)
                        fr["cell_label"] = lbl
                        push!(call_chain, Dict{String,Any}(
                            "func" => get(fr, "func", nothing),
                            "sig" => get(fr, "sig", nothing),
                            "cell" => get(fr, "cell", nothing),
                            "line" => get(fr, "line", nothing),
                            "loc" => get(fr, "loc", nothing),
                            "cell_label" => lbl,
                            "is_user_cell" => get(fr, "is_user_cell", false),
                            "is_anon" => get(fr, "is_anon", false),
                            "is_stdlib" => get(fr, "is_stdlib", false),
                        ))
                    end
                    diag["call_chain"] = call_chain
                end

                is_other = oc !== nothing && lowercase(String(oc)) != lowercase(cf.cell_id)
                occode = is_other ? _cell_code(oc) : nothing
                if occode !== nothing
                    rec["offending_code"] = occode
                end

                src_for_preview = occode !== nothing ? occode : code
                active_line = get(diag, "line", nothing)
                active_line_int = active_line isa Integer && active_line > 0 ? Int(active_line) : nothing
                if src_for_preview !== nothing
                    ctx = _context_lines_for(src_for_preview, active_line_int)
                    if !isempty(ctx)
                        rec["context_lines"] = ctx
                    end
                    if active_line_int !== nothing
                        rec["offending_line"] = active_line_int
                        clines = split(replace(src_for_preview, "\r\n" => "\n"), '\n')
                        if 1 <= active_line_int <= length(clines)
                            rec["offending_snippet"] = String(clines[active_line_int])
                        end
                    end
                end

                origin_label = if oc !== nothing
                    prefix = is_other ? "Other" : "Local"
                    active_line_int !== nothing ? "$(prefix): line $(active_line_int)" : prefix
                else
                    get(diag, "loc", nothing)
                end
                origin_label !== nothing && (diag["origin_label"] = origin_label)

                hint = _diagnostic_hint(diag, src_for_preview)
                hint !== nothing && (diag["hint"] = hint)

                rec["diag"] = diag
            end
            explicit[cf.cell_id] = rec
        end
        cell_records = [
            get(explicit, id) do
                Dict("id" => id, "ok" => false,
                     "reasons" => isempty(island.reasons) ? ["group degraded"] : island.reasons)
            end for id in dependent_cell_ids
        ]

        push!(report, Dict(
            "bonds" => string.(g.bond_names),
            "arg_types" => string.(island.arg_types),
            "judgement" => !ship ? "fallback" :
                           any(r -> !r["ok"], cell_records) ? "partial" : "island",
            "fallback_kind" => configured_fallback ? "configured" : nothing,
            "reasons" => island.reasons,
            "oracle_samples" => oracle === nothing ? 0 : oracle.samples_run,
            "oracle_skipped" => oracle === nothing ? nothing : oracle.skipped_reason,
            "cells" => cell_records,
        ))
        push!(all_islands, island)
        if ship
            push!(islands, island)
            @info "🏝️ island compiled" url_path bonds = island.bond_names cells =
                length(island.cells) failed_cells = length(island.cell_failures) wasm_kb =
                round(length(island.bytes) / 1024; digits=1) oracle_samples =
                oracle === nothing ? 0 : oracle.samples_run
        else
            @warn "🏝️ bond group degraded to fallback" url_path bonds = g.bond_names reasons =
                island.reasons
        end
    end

    # make the EXPORTED initial state self-consistent: synthetic-initial groups
    # ran headless with `missing` — set their introspected initials through the
    # real bond machinery so the re-snapshotted statefile shows real bodies
    # (callers re-take notebook_to_js after this returns)
    for (g, island) in zip(groups, all_islands)
        (island.ok && !isempty(island.cells) && g.synthetic_initials) || continue
        try
            run = RunningNotebook(; path=string(notebook.path), notebook,
                original_state, bond_connections=connections)
            bonds = Dict{Symbol,Any}(
                n => Dict{String,Any}("value" => _raw_initial(g, j))
                for (j, n) in enumerate(g.bond_names))
            run_bonds_get_patches(session, run, bonds, nothing)
        catch e
            @warn "🏝️ initial-state refresh failed for group" bonds = g.bond_names exception = e
        end
    end

    islands_dirname = without_pluto_file_extension(basename(url_path)) * ".islands"
    assets_dir = joinpath(output_dir, dirname(url_path), islands_dirname)
    # the judgement report is written even when NO island shipped -- it is the
    # debugging/metric surface AND drives the shim's fallback-warning chrome.
    report = _scrub_report_value(report)
    mkpath(assets_dir)
    write(joinpath(assets_dir, "report.json"), JSON.json(report))

    # ship the shim even with zero islands: it still serves bondconnections
    # (the FULL bond graph lets non-island staterequests pass through to
    # precompute files / a live slider server) and decorates fallback cells
    bond_graph = Dict(string(k) => string.(v) for (k, v) in connections)
    runtime_fallback_groups = [
        Dict(
            "bonds" => r["bonds"],
            "judgement" => "fallback",
            "fallback_kind" => get(r, "fallback_kind", nothing),
        )
        for r in report if r["judgement"] == "fallback"
    ]
    write_island_assets(assets_dir, islands; bond_graph, fallback_warnings,
        fallback_groups=runtime_fallback_groups, shared_fonts_path)
    # Accurate, CELL-LEVEL coverage. A "partial" group ships an island but STILL has
    # fallback cells — those are non-interactive on the deployed page, so the group-level
    # island count overstates interactivity (the count then disagrees with what you see
    # on GitHub Pages). Count what actually ships, per cell. `coverage.json` is the
    # source of truth for audits / the CI island-count gate / the site.
    cell_recs = collect(Iterators.flatten(r["cells"] for r in report))
    coverage = Dict(
        "groups" => Dict(
            "island"   => count(r -> r["judgement"] == "island", report),
            "partial"  => count(r -> r["judgement"] == "partial", report),
            "fallback" => count(r -> r["judgement"] == "fallback", report),
            "total"    => length(report)),
        "cells" => Dict(
            "interactive" => count(c -> c["ok"], cell_recs),
            "fallback"    => count(c -> !c["ok"], cell_recs),
            "total"       => length(cell_recs)))
    write(joinpath(assets_dir, "coverage.json"), JSON.json(coverage))
    @info "🏝️ wasm islands written" url_path islands_shipped = length(islands) groups_island =
        coverage["groups"]["island"] groups_partial = coverage["groups"]["partial"] groups_fallback =
        coverage["groups"]["fallback"] cells_interactive = coverage["cells"]["interactive"] cells_fallback =
        coverage["cells"]["fallback"] dir = assets_dir
    islands_dirname
end

function _url_path_segment(s::AbstractString)::String
    out = IOBuffer()
    for b in codeunits(String(s))
        if (UInt8('A') <= b <= UInt8('Z')) || (UInt8('a') <= b <= UInt8('z')) ||
           (UInt8('0') <= b <= UInt8('9')) || b in (UInt8('-'), UInt8('_'), UInt8('.'), UInt8('~'))
            write(out, b)
        else
            print(out, '%', uppercase(string(b; base=16, pad=2)))
        end
    end
    String(take!(out))
end

"""
Inject the islands shim `<script>` into exported HTML (idempotent). The tag
goes right after `<head>` so fetch interception is installed before any
editor module executes.
"""
function inject_islands_script(html::String, islands_dirname::String)::String
    enc_dir = _url_path_segment(islands_dirname)
    tag = "<script src=\"./$(enc_dir)/shim.js\"></script>"
    warning = _file_protocol_warning_script()
    warning_marker = "<script id=\"snapshot-file-protocol-warning\">"
    occursin(tag, html) && occursin(warning_marker, html) && return html
    insertion = (occursin(warning_marker, html) ? "" : warning) *
                (occursin(tag, html) ? "" : tag)
    replace(html, "<head>" => "<head>" * insertion; count=1)
end

function _file_protocol_warning_script()
    """<script id="snapshot-file-protocol-warning">
(function () {
  if (window.location.protocol !== "file:") return;
  function showSnapshotFileWarning() {
    if (document.getElementById("snapshot-file-protocol-warning-banner")) return;
    var banner = document.createElement("div");
    banner.id = "snapshot-file-protocol-warning-banner";
    banner.setAttribute("role", "alert");
    banner.style.cssText = "position:fixed;z-index:2147483647;left:16px;right:16px;top:16px;padding:16px 20px;border:2px solid #b45309;border-radius:12px;background:#fffbeb;color:#451a03;font:600 16px/1.45 system-ui,sans-serif;box-shadow:0 12px 35px #0003";
    banner.textContent = "This directory-style Snapshot export was opened directly from disk, so the browser cannot load its neighboring WebAssembly assets. Export with single_file=true for one directly openable HTML file, or serve this export directory over HTTP.";
    document.body.prepend(banner);
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", showSnapshotFileWarning, { once: true });
  else showSnapshotFileWarning();
})();
</script>"""
end

"""
Inline the Snapshot-generated browser assets used by an island export.

The ordinary directory format remains the efficient default. This transform is
reserved for `single_file=true`: it installs an in-document JSON registry
(`islands.json`, referenced `.wasm` modules, optional `fonts_url`, and optional
`report.json`) with single-layer base64 only for binary `.wasm` modules, embeds
the island runtime, and removes the file-protocol warning.
"""
function _inline_island_assets(
    html::String,
    output_dir::AbstractString,
    islands_dirname::AbstractString,
)::String
    assets_dir = joinpath(output_dir, islands_dirname)
    manifest_path = joinpath(assets_dir, "islands.json")
    shim_path = joinpath(assets_dir, "shim.js")
    isfile(manifest_path) || error("Snapshot island manifest is missing")
    isfile(shim_path) || error("Snapshot island runtime is missing")

    manifest = JSON.parsefile(manifest_path)
    files = Dict{String,Any}()

    # Whitelist ONLY referenced wasm modules (and any linked_modules) instead
    # of sweeping orphan files or coverage.json into single-file output.
    for g in get(manifest, "groups", Any[])
        wname = get(g, "wasm", nothing)
        if wname isa AbstractString && !isempty(wname)
            wpath = normpath(joinpath(assets_dir, wname))
            isfile(wpath) || error("Snapshot island module is missing: $wname")
            files[_portable_asset_key(wname)] = base64encode(read(wpath))
        end
        target = get(g, "target", nothing)
        if target isa AbstractDict
            for lm in get(target, "linked_modules", Any[])
                lname = get(lm, "file", nothing)
                if lname isa AbstractString && !isempty(lname)
                    lpath = normpath(joinpath(assets_dir, lname))
                    isfile(lpath) && (files[_portable_asset_key(lname)] = base64encode(read(lpath)))
                end
            end
        end
    end

    # A collection or single-notebook export may deduplicate WasmMakie's font atlas.
    # Embed JSON payloads directly in the <script type="application/json"> registry
    # (0% base64 overhead instead of +33% / +78%).
    fonts_url = get(manifest, "fonts_url", nothing)
    if fonts_url isa AbstractString && !isempty(fonts_url)
        fonts_path = normpath(joinpath(assets_dir, fonts_url))
        isfile(fonts_path) || error("Snapshot shared font asset is missing: $fonts_url")
        normalized_fonts_url = _portable_asset_key(fonts_url)
        manifest["fonts_url"] = normalized_fonts_url
        files[normalized_fonts_url] = JSON.parsefile(fonts_path)
    end

    report_path = joinpath(assets_dir, "report.json")
    if isfile(report_path)
        files["report.json"] = JSON.parsefile(report_path)
    end

    files["islands.json"] = manifest

    bootstrap = _embedded_assets_bootstrap(files)
    shim = read(shim_path, String)
    occursin(r"</script"i, shim) && error(
        "Snapshot island runtime unexpectedly contains a closing script tag")
    inline_tag = string(bootstrap,
        "<script data-therapy-rerun=\"blocking\">", shim, "</script>")

    enc_dir = _url_path_segment(islands_dirname)
    candidates = (
        "<script data-therapy-rerun=\"blocking\" src=\"$enc_dir/shim.js\"></script>",
        "<script src=\"./$enc_dir/shim.js\"></script>",
        "<script data-therapy-rerun=\"blocking\" src=\"$islands_dirname/shim.js\"></script>",
        "<script src=\"./$islands_dirname/shim.js\"></script>",
    )
    replaced = false
    for tag in candidates
        if occursin(tag, html)
            html = replace(html, tag => inline_tag; count=1)
            replaced = true
            break
        end
    end
    replaced || error("Snapshot could not locate the island runtime tag to inline")
    replace(html, _file_protocol_warning_script() => ""; count=1)
end

_portable_asset_key(path::AbstractString) = replace(String(path), '\\' => '/')

function _embedded_assets_bootstrap(files::AbstractDict)
    # Emit a pure JSON <script type="application/json"> block instead of executable
    # JS + outer base64. Escaping `<` as `\u003c` guarantees hostile keys or payloads
    # cannot prematurely close the script element while preserving exact JSON text.
    raw_json = replace(JSON.json(files), "<" => "\\u003c")
    string("<script type=\"application/json\" id=\"snapshot-embedded-assets\">",
           raw_json, "</script>")
end

# ─────────────────────────────────────────────────────────────────────────────
# Notebook export (lean Therapy output by default; classic Pluto compatibility
# mode remains available explicitly — Pluto APIs only)
# ─────────────────────────────────────────────────────────────────────────────

"""
    export_notebook(notebook_path; output_dir=dirname(abspath(notebook_path)),
                    islands=true, verify=true, oracle_samples=5,
                    max_wasm_size_per_group=5_000_000,
                    force_fallback_bonds=(), optimize=:size,
                    baked_state=true, baked_notebookfile=true,
                    disable_ui=true, pluto_cdn_root=nothing,
                    session=nothing, env_dir=nothing, shared_fonts_path=nothing,
                    therapy=true, theme_picker=true, fragment=false,
                    fragment_dependencies=:inline, assets_base="",
                    single_file=false, cache_dir=..., use_cache=true) -> output html path

Run a Pluto notebook and write a static HTML export where every compilable
`@bind` group is interactive via WasmTarget-compiled wasm islands with no Julia
server and no precomputed request files. Cells whose bond group cannot compile
keep their original content and are decorated with a Pluto-style warning
explaining why.

Options:
- `islands`: compile reactive `@bind` groups to WasmGC islands (default `true`).
- `verify`: verify initial outputs under bundled Node 24 and run `differential_oracle`.
- `oracle_samples`: sampled bond combinations tested per group (default `5`).
- `max_wasm_size_per_group`: per-module Wasm size cap before falling back (default `5_000_000`).
- `force_fallback_bonds`: collection of `@bind` names forced to static fallback.
- `optimize`: `:size` (default, `-Os`), `:Oz`, `:O2`, `:speed` (`-O3`), `:debug`
  (unoptimized preserving debug/name sections when supported), or `false`.
- `therapy`: emit a lean Therapy component by default (`true`), or pass `false`
  for the legacy full-Pluto export (where `baked_state`, `baked_notebookfile`,
  `disable_ui`, and `pluto_cdn_root` apply).
- `theme_picker`: include the floating DaisyUI theme selector on standalone pages.
- `fragment` / `fragment_dependencies` / `assets_base`: write `<name>.fragment.html`
  with `@scope`-isolated CSS (`:inline` dependencies or `:host` for shared layouts).
- `single_file`: embed referenced island assets in one portable HTML file.
- `shared_fonts_path`: optional shared WasmMakie font atlas path across exports.
- `cache_dir` / `use_cache`: content-addressed export cache settings (or `SNAPSHOT_CACHE=0`).
"""
function export_notebook(
    notebook_path::AbstractString;
    output_dir::AbstractString=dirname(abspath(notebook_path)),
    islands::Bool=true,
    verify::Bool=true,
    oracle_samples::Integer=5,
    oracle_rtol::Real=DEFAULT_ORACLE_RTOL,
    oracle_atol::Real=DEFAULT_ORACLE_ATOL,
    oracle_tol::Union{Nothing,Real}=nothing,
    max_wasm_size_per_group::Integer=5_000_000,
    force_fallback_bonds=(),
    optimize=:size,
    baked_state::Bool=true,
    baked_notebookfile::Bool=true,
    disable_ui::Bool=true,
    pluto_cdn_root::Union{Nothing,String}=nothing,
    session::Union{Nothing,Pluto.ServerSession}=nothing,
    env_dir::Union{Nothing,String}=nothing,
    shared_fonts_path::Union{Nothing,AbstractString}=nothing,
    # Default: emit a LEAN standalone page (SSR cells + the wasm islands driven
    # directly from HTML inputs), no Pluto frontend / no baked statefile.
    therapy::Bool=true,
    # therapy-only: render the floating theme picker (true for standalone pages;
    # pass false when embedding in a host app that supplies its own picker).
    theme_picker::Bool=true,
    # therapy-only: ALSO write `<name>.fragment.html` — a native-inline component
    # (no <html>/<body>, @scope-isolated CSS, asset URLs left as the `assets_base`
    # placeholder) for embedding directly into a host app / collection shell.
    fragment::Bool=false,
    # Fragment dependency contract. `:inline` preserves the public, dependency-complete
    # fragment API. Snapshot-owned hosts may opt into `:host` to load the pinned
    # document-global DaisyUI/KaTeX resources once for an entire collection.
    fragment_dependencies::Symbol=:inline,
    assets_base::AbstractString="",
    # Portable delivery: one double-clickable HTML file with all
    # Snapshot-generated runtime assets embedded in the document.
    single_file::Bool=false,
    # Optional content-addressed export cache directory (also configurable via
    # SNAPSHOT_CACHE_DIR). Opt out with use_cache=false or SNAPSHOT_CACHE=0.
    cache_dir::Union{Nothing,AbstractString}=let d = get(ENV, "SNAPSHOT_CACHE_DIR", "")
        isempty(d) ? nothing : d
    end,
    use_cache::Bool=true,
)
    single_file && fragment && throw(ArgumentError(
        "single_file=true cannot be combined with fragment=true; use the ordinary split export for Therapy embedding"))
    single_file && !therapy && throw(ArgumentError(
        "single_file=true is supported by the lean Therapy-style export; omit therapy=false"))
    mkpath(output_dir)
    jl_contents = read(notebook_path, String)
    name = without_pluto_file_extension(basename(notebook_path))

    # Content-addressed cache lookup (skipped when force_fallback_bonds validation
    # or explicit opt-out applies; only hits after validating cache_key).
    cache_key = nothing
    if use_cache && cache_dir !== nothing && get(ENV, "SNAPSHOT_CACHE", "1") != "0" && isempty(force_fallback_bonds)
        cache_key = notebook_export_cache_key(
            notebook_path;
            islands, therapy, theme_picker, single_file, fragment,
            fragment_dependencies, assets_base, optimize, verify,
            oracle_samples, oracle_rtol, oracle_atol, oracle_tol,
            max_wasm_size_per_group, force_fallback_bonds,
            baked_state, baked_notebookfile, disable_ui, pluto_cdn_root,
            shared_fonts_path,
        )
        restored = restore_cached_export(cache_dir, cache_key, output_dir, name; shared_fonts_path)
        if restored !== nothing
            @info "🏝️ notebook export cache hit" notebook = basename(notebook_path) key = cache_key[1:12]
            return restored
        end
    end

    own_session = session === nothing
    session = something(session, Pluto.ServerSession())
    notebook = Pluto.SessionActions.open(session, abspath(notebook_path); run_async=false)
    original_state = Pluto.notebook_to_js(notebook)
    delete!(original_state, "status_tree")

    islands_dirname = nothing
    if islands
        islands_dirname = try
            generate_wasm_islands(
                session, notebook, original_state;
                output_dir, url_path=basename(notebook_path),
                verify, oracle_samples, oracle_rtol, oracle_atol, oracle_tol,
                max_wasm_size_per_group, env_dir, optimize,
                shared_fonts_path, force_fallback_bonds)
        catch e
            if e isa InvalidFallbackBondSelection
                Pluto.SessionActions.shutdown(session, notebook; async=false)
                own_session && @async nothing
                rethrow()
            end
            @error "🏝️ island generation failed — exporting static" exception =
                (e, catch_backtrace())
            nothing
        end
    end

    if islands_dirname !== nothing
        # island generation may have set synthetic initials in the workspace —
        # re-snapshot so the exported initial state matches the widgets
        original_state = Pluto.notebook_to_js(notebook)
        delete!(original_state, "status_tree")
    end

    Pluto.SessionActions.shutdown(session, notebook; async=false)
    own_session && @async nothing  # session owns no server; nothing to stop

    # write export files (Pluto.generate_html — same output as PSS / the
    # in-Pluto export button)
    export_html_path = joinpath(output_dir, name * ".html")
    if therapy
        # lean Therapy-style export: SSR the cells + drive the wasm islands from
        # plain HTML inputs (no Pluto frontend, no 2.6 MB baked statefile).
        html = generate_therapy_html(notebook, output_dir, name, islands_dirname;
            theme_picker, shared_fonts_path=(single_file ? nothing : shared_fonts_path))
        remove_embedded_assets = single_file && islands_dirname !== nothing
        if remove_embedded_assets
            html = _inline_island_assets(html, output_dir, islands_dirname)
        end
        write(export_html_path, html)
        # Keep the split assets intact unless the complete replacement HTML was
        # written successfully. A failed write must never destroy the runnable
        # directory export that may already exist.
        remove_embedded_assets &&
            rm(joinpath(output_dir, islands_dirname); recursive=true, force=true)
        # native-inline component fragment (no iframe): same SSR cells + islands, but
        # CSS @scope-isolated and asset URLs = the `assets_base` placeholder the host
        # rewrites. One notebook run → both the standalone page and the embeddable.
        if fragment
            frag_path = joinpath(output_dir, name * ".fragment.html")
            write(frag_path, generate_therapy_html(notebook, output_dir, name, islands_dirname;
                theme_picker=false, fragment=true, fragment_dependencies, assets_base,
                shared_fonts_path))
        end
        if cache_key !== nothing && cache_dir !== nothing
            store_cached_export(cache_dir, cache_key, output_dir, name; shared_fonts_path)
        end
        return export_html_path
    end
    statefile_js = if baked_state
        "\"data:;base64,$(base64encode(io -> Pluto.pack(io, original_state)))\""
    else
        statefile_path = joinpath(output_dir, name * ".plutostate")
        write(statefile_path, sprint(Pluto.pack, original_state))
        repr(basename(statefile_path))
    end
    notebookfile_js = if baked_notebookfile
        "\"data:text/julia;charset=utf-8;base64,$(base64encode(jl_contents))\""
    else
        export_jl_path = joinpath(output_dir, name * ".jl")
        abspath(export_jl_path) == abspath(notebook_path) || write(export_jl_path, jl_contents)
        repr(basename(export_jl_path))
    end

    frontmatter = convert(
        Pluto.FrontMatter,
        get(() -> Pluto.FrontMatter(),
            get(() -> Dict{String,Any}(), original_state, "metadata"), "frontmatter"),
    )

    html = Pluto.generate_html(;
        pluto_cdn_root,
        version=Pluto.PLUTO_VERSION,
        notebookfile_js,
        statefile_js,
        # the shim impersonates a slider server in-tab; the client must engage
        slider_server_url_js=islands_dirname === nothing ? "undefined" : "\".\"",
        binder_url_js="undefined",
        disable_ui,
        header_html=Pluto.frontmatter_html(frontmatter),
    )
    islands_dirname !== nothing && (html = inject_islands_script(html, islands_dirname))
    write(export_html_path, html)
    if cache_key !== nothing && cache_dir !== nothing
        store_cached_export(cache_dir, cache_key, output_dir, name; shared_fonts_path)
    end
    export_html_path
end

"""
    generate_therapy_html(notebook, output_dir, name, islands_dirname) -> String

Lean export: SSR every cell to plain HTML, render reactive (island) cells as
`#out-<id>` mount points, and load the island shim + a tiny wiring script that
drives `window.__pi_renderAll` from any `<bond def>` input. No Pluto frontend, no
2.6 MB baked statefile — the wasm islands regenerate every reactive cell in-browser.
"""
function generate_therapy_html(notebook, output_dir::AbstractString, name::AbstractString,
                               islands_dirname::Union{Nothing,AbstractString};
                               theme_picker::Bool=true,
                               fragment::Bool=false,
                               fragment_dependencies::Symbol=:inline,
                               assets_base::AbstractString="",
                               shared_fonts_path::Union{Nothing,AbstractString}=nothing)
    fragment_dependencies in (:inline, :host) || throw(ArgumentError(
        "fragment_dependencies must be :inline or :host, got $(repr(fragment_dependencies))"))
    # which cells are reactive island cells? (their output is regenerated by wasm)
    island_cell_ids = Set{String}()
    if islands_dirname !== nothing
        mpath = joinpath(output_dir, islands_dirname, "islands.json")
        if isfile(mpath)
            man = JSON.parsefile(mpath)
            for g in get(man, "groups", Any[]), c in get(g, "cells", Any[])
                push!(island_cell_ids, string(c["id"]))
            end
        end
    end
    # ── Pluto-faithful per-cell rendering: THREE visibility states Pluto encodes ──
    #   • code SHOWN  (code_folded=false, non-markdown) → syntax-highlighted code
    #     block (.pl-code) ABOVE the output, so e.g. `f` makes sense as the output
    #     of `function f(…)`.
    #   • code HIDDEN (code_folded=true)               → output only; the code is
    #     truly ABSENT from the DOM (= Therapy Show(false) for a static export).
    #   • markdown cells (`md"…"`)                     → rendered prose, never the
    #     `md"…"` source, regardless of fold state.
    #   • output SUPPRESSED (trailing `;`)             → empty body → no output div.
    _esc(s) = replace(replace(replace(s, "&" => "&amp;"), "<" => "&lt;"), ">" => "&gt;")
    _esc_attr(s) = replace(replace(_esc(s), "\"" => "&quot;"), "'" => "&#39;")
    _is_md(c) = (cc = lstrip(c); startswith(cc, "md\"") || startswith(cc, "@md") || startswith(cc, "Markdown."))
    # Pluto tree+object body (a Dict) → the same <pluto-tree>/<p-r>/<p-k>/<p-v> DOM
    # the shim emits, so the ported treeview.css styles it 1-1. Mirrors shim.js
    # tree_to_html: containers collapse to `[v1, v2, …]`, scalars are their text repr.
    # `budget` caps total rendered nodes (Pluto's treeview truncates large structures
    # too); leaf strings are length-capped. Keeps a baked array/matrix preview small
    # instead of inlining the whole thing.
    function _tree_html(b, budget=Ref(120))
        b isa AbstractString && return _esc(first(b, 4000))
        if b isa AbstractDict && haskey(b, :elements)
            kind = _esc(string(get(b, :type, "Array")))
            els = b[:elements]; io2 = IOBuffer(); shown = 0
            for el in els
                budget[] -= 1
                if budget[] <= 0
                    print(io2, "<p-r><p-k></p-k><p-v>… ", length(els) - shown, " more</p-v></p-r>")
                    break
                end
                shown += 1
                tup = el isa Tuple || el isa AbstractVector
                k = tup && length(el) >= 1 ? el[1] : ""
                inner = tup && length(el) >= 2 ? el[2] : el
                cbody = (inner isa Tuple || inner isa AbstractVector) && length(inner) >= 1 ? inner[1] : inner
                print(io2, "<p-r><p-k>", _esc(string(k)), "</p-k><p-v>", _tree_html(cbody, budget), "</p-v></p-r>")
            end
            return string("<pluto-tree class=\"collapsed ", kind, "\"><pluto-tree-prefix></pluto-tree-prefix><pluto-tree-items class=\"", kind, "\">", String(take!(io2)), "</pluto-tree-items></pluto-tree>")
        end
        return _esc(first(string(b), 4000))
    end
    # Pluto's stacktrace output is a structured Dict. Treating it as an ordinary
    # tree exposes internal paths and thousands of characters of implementation
    # detail in the exported document. Keep the failure honest and visible, but
    # render the concise user-facing message; the full trace remains reproducible
    # in the original notebook without publishing machine-specific details.
    function _error_html(body)
        getkey(d, key, default=nothing) = try
            haskey(d, key) ? d[key] : haskey(d, string(key)) ? d[string(key)] : default
        catch
            default
        end
        msg = body isa AbstractDict ?
              something(getkey(body, :msg), getkey(body, :plain_error), "Notebook cell failed") :
              string(body)
        # Pluto messages sometimes arrive with a complete stack trace appended.
        # Stop at that boundary while retaining multiline exception details above it.
        summary = first(split(string(msg), "\nStacktrace:"; limit=2))
        # Match Pluto's native concise/no-stack error component structure. The
        # exported document already carries Pluto's own `jlerror` CSS, remapped
        # onto Snapshot/DaisyUI theme tokens in pluto_css.jl. Keeping the native
        # DOM shape gives every collection theme Pluto's established hierarchy
        # without shipping the editor runtime or exposing a machine-local trace.
        return string(
            "<jlerror class=\"snapshot-error\">",
            "<div class=\"error-header\"><secret-h1>Notebook cell failed</secret-h1></div>",
            "<header translate=\"no\"><p>",
            _esc(first(summary, 2000)),
            "</p></header></jlerror>",
        )
    end
    function _published_objects_js(cell)
        pub = hasproperty(cell, :published_objects) ? cell.published_objects : nothing
        if !(pub isa AbstractDict) || isempty(pub)
            return "const getPublishedObject=window.__snapNoopPub;"
        end
        entries = Dict{String, Any}()
        for (k, v) in pub
            ks = string(k)
            if v isa AbstractVector{UInt8}
                entries[ks] = Dict{String, Any}("__b64" => base64encode(v))
            elseif v isa AbstractString || v isa Number || v isa Bool || v === nothing ||
                   v isa AbstractArray || v isa AbstractDict
                entries[ks] = Dict{String, Any}("v" => v)
            end
        end
        isempty(entries) && return "const getPublishedObject=window.__snapNoopPub;"
        raw_json = replace(JSON.json(entries), "</" => "<\\/")
        return string(
            "const __pub=", raw_json, ";",
            "const getPublishedObject=function(id){return window.__snapGetPub(__pub,id);};",
        )
    end

    has_wrapped_scripts = Ref(false)
    function _wrap_cell_scripts(html_str::AbstractString, pub_js::AbstractString)
        return replace(html_str, r"<script([^>]*)>(.*?)</script>"s => function (whole)
            m = match(r"<script([^>]*)>(.*?)</script>"s, whole)
            attrs, inner = m.captures
            occursin(r"\bsrc\s*="i, attrs) && return whole
            (occursin("closest(\"pluto-cell\")", inner) && occursin("closest(\"pluto-editor\")", inner) && !occursin("plutoui-toc", inner)) && return ""
            has_wrapped_scripts[] = true
            string("<script data-therapy-rerun", attrs, ">(function(){\"use strict\";",
                "const currentScript=document.currentScript;",
                "let __invalidate;const invalidation=new Promise(function(resolve){__invalidate=resolve;});",
                "window.addEventListener('therapy:router:before-swap',function(){__invalidate();},{once:true});",
                pub_js,
                "const html=window.__snapHtml,Generators=window.__snapGenerators;",
                "const __run=async function(){\n", inner, "\n};",
                "window.__snapMountRun(currentScript,__run);",
                "})();</script>")
        end)
    end

    # Render Pluto's `application/vnd.pluto.reactdomelement+object` (used by
    # PlutoTeachingTools.TwoColumn, PlutoUI.WideCell, PlutoUI.Sidebar, etc.)
    # into real HTML instead of falling through to `string(Dict{Symbol,Any}(...))`.
    function _react_dom_html(node, wrap_scripts, depth::Int=0)
        depth > 64 && return ""
        if node isa AbstractString
            return _esc(node)
        elseif !(node isa AbstractDict)
            return _tree_html(node)
        end
        getk(d, k, default=nothing) = haskey(d, k) ? d[k] : haskey(d, string(k)) ? d[string(k)] : default
        tag_raw = getk(node, :tag, nothing)
        tag_raw === nothing && return _tree_html(node)
        tag = string(tag_raw)
        occursin(r"^[A-Za-z][A-Za-z0-9-]*$", tag) || return _esc(string(node))
        attrs = getk(node, :attributes, nothing)
        children = getk(node, :children, nothing)
        io_r = IOBuffer()
        print(io_r, "<", tag)
        if attrs isa AbstractDict
            for (ak, av) in attrs
                av === nothing && continue
                av === false && continue
                aname = string(ak)
                aname == "className" && (aname = "class")
                occursin(r"^[A-Za-z_:][A-Za-z0-9_.:-]*$", aname) || continue
                if av === true
                    print(io_r, " ", aname)
                elseif av isa AbstractDict && aname == "style"
                    st = join((string(sk, ":", sv) for (sk, sv) in av if sv !== nothing), ";")
                    print(io_r, " style=\"", _esc_attr(st), "\"")
                else
                    print(io_r, " ", aname, "=\"", _esc_attr(string(av)), "\"")
                end
            end
        end
        print(io_r, ">")
        if children isa AbstractVector
            for ch in children
                if ch isa Tuple && length(ch) >= 2
                    cb, cm = ch[1], string(ch[2])
                    if cm == "text/html"
                        print(io_r, wrap_scripts(string(cb)))
                    elseif cm == "application/vnd.pluto.reactdomelement+object"
                        print(io_r, _react_dom_html(cb, wrap_scripts, depth + 1))
                    elseif cm == "application/vnd.pluto.tree+object"
                        print(io_r, _tree_html(cb))
                    elseif cm == "application/vnd.pluto.stacktrace+object"
                        print(io_r, _error_html(cb))
                    elseif cm == "text/plain"
                        print(io_r, "<pre class=\"pl-plain\">", _esc(string(cb)), "</pre>")
                    elseif cm == "image/svg+xml"
                        print(io_r, cb isa AbstractVector{UInt8} ? String(copy(cb)) : string(cb))
                    elseif startswith(cm, "image/") && cb isa AbstractVector{UInt8}
                        print(io_r, "<img src=\"data:", _esc_attr(cm), ";base64,", base64encode(cb), "\" alt=\"\">")
                    else
                        print(io_r, _esc(string(cb)))
                    end
                elseif ch isa AbstractDict
                    print(io_r, _react_dom_html(ch, wrap_scripts, depth + 1))
                else
                    print(io_r, _esc(string(ch)))
                end
            end
        end
        if !(lowercase(tag) in ("area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"))
            print(io_r, "</", tag, ">")
        end
        return String(take!(io_r))
    end

    has_toc = false
    cells_io = IOBuffer()
    for id in notebook.cell_order
        cell = get(notebook.cells_dict, id, nothing)
        cell === nothing && continue
        cid = string(id)
        code = cell.code
        folded = cell.code_folded
        body = cell.output.body
        mime = string(cell.output.mime)
        pub_js = _published_objects_js(cell)
        # PlutoUI.TableOfContents needs Pluto's own DOM — detect on raw `body`
        # BEFORE `_wrap_cell_scripts`, skip its captured widget output (and raw
        # inline <style>), and render our scoped embedded ToC in the shell instead.
        # Detect the semantic output element, never a source-code substring:
        # comments, strings, aliases, and helper functions may legitimately
        # mention `TableOfContents` without being the widget.
        is_toc_output = mime == "text/html" && body isa AbstractString &&
            occursin(r"""<(?:nav|div)\b[^>]*\bclass\s*=\s*["'][^"']*\bplutoui-toc\b""", body)
        if is_toc_output
            has_toc = true
            continue
        end
        bodystr = body isa AbstractString ? _wrap_cell_scripts(body, pub_js) : ""
        is_island = cid in island_cell_ids
        show_code = !folded && !_is_md(code) && !isempty(strip(code))
        # Pluto's captured output, baked 1-1 at BASE level: a string body as-is;
        # reactdomelement+object (TwoColumn, WideCell, Sidebar) → real HTML;
        # tree+object body (Vector/Tuple/struct) → Pluto's own <pluto-tree> DOM. An
        # island REPLACES this on a successful wasm render; if that render throws, the
        # shim drops a loud !!! warning here — the captured value is ALWAYS shown, never
        # a blank. Empty body = Pluto suppressed it (trailing `;`) → no output div.
        baked = (mime == "application/vnd.pluto.stacktrace+object" || mime == "application/vnd.pluto.parseerror+object") ? _error_html(body) :
                mime == "application/vnd.pluto.reactdomelement+object" ? _react_dom_html(body, s -> _wrap_cell_scripts(s, pub_js)) :
                mime == "image/svg+xml" && body isa AbstractVector{UInt8} ? String(copy(body)) :
                startswith(mime, "image/") && body isa AbstractVector{UInt8} ?
                    string("<img src=\"data:", _esc_attr(mime), ";base64,", base64encode(body), "\" alt=\"\" style=\"max-width:100%;height:auto;\">") :
                body isa AbstractString ? bodystr : _tree_html(body)
        # an island RE-RENDERS its output, so baking a LARGE captured body (a big
        # array tree, a base64 image) would only bloat the page as a redundant
        # fallback — keep the base layer only when it's small (tuples, numbers,
        # short values); large outputs rely on the island (+ the loud warning on fail).
        is_island && length(baked) > 8192 && (baked = "")
        has_out = is_island || !isempty(strip(baked))
        (show_code || has_out) || continue
        print(cells_io, "<div class=\"pl-cell\">")
        # Pluto order: OUTPUT on top, code BELOW it, wrapped in <pluto-output> so the
        # ported Pluto output CSS (editor.css + treeview.css) applies 1-1.
        # every mount gets id="out-<cid>" so the shim can find it — islands to
        # re-render, and FALLBACK cells (bond group that couldn't compile) to receive
        # the loud !!! warning. (Was island-only, so fallback cells got no warning.)
        if is_island
            print(cells_io, "<pluto-output class=\"rich_output\" data-mime=\"", _esc_attr(mime),
                "\" id=\"out-", cid, "\">", baked, "</pluto-output>")
        elseif !isempty(strip(baked))
            print(cells_io, "<pluto-output class=\"rich_output\" data-mime=\"", _esc_attr(mime),
                "\" id=\"out-", cid, "\">", baked, "</pluto-output>")
        end
        show_code && print(cells_io,
            "<pre class=\"pl-code\"><code class=\"pl-jl\">", _esc(code), "</code></pre>")
        println(cells_io, "</div>")
    end
    cells_html = String(take!(cells_io))
    # When a shared_fonts_path sidecar is configured (non-single-file multi-notebook export),
    # hoist even a single static WasmMakie `canvas2d_load_fonts([...])` payload (> 4 KB) out of
    # the HTML/fragment into the shared JSON sidecar so static figures don't duplicate 1.9 MB inline.
    if shared_fonts_path !== nothing
        static_font_pat = r"canvas2d_load_fonts\((\[\{\"family\":.*?\])\)"s
        first_payload = nothing
        for m in eachmatch(static_font_pat, cells_html)
            p = String(m.captures[1])
            if length(p) >= 4096
                first_payload = p
                break
            end
        end
        if first_payload !== nothing
            existing_ok = isfile(shared_fonts_path) && length(try read(shared_fonts_path, String) catch; "" end) >= 4096
            if !existing_ok
                mkpath(dirname(shared_fonts_path))
                write(shared_fonts_path, first_payload)
            end
            shared_rel = replace(relpath(shared_fonts_path, output_dir), "\\" => "/")
            shared_url = (fragment && !isempty(assets_base)) ?
                string(rstrip(assets_base, '/'), "/", shared_rel) : shared_rel
            cells_html = replace(cells_html,
                static_font_pat => function (whole)
                    m = match(static_font_pat, whole)
                    (m !== nothing && length(m.captures[1]) >= 4096) ?
                        "window.__snapLoadSharedFonts(canvas2d_load_fonts)" : whole
                end)
            cells_html = string(
                "<script data-therapy-rerun=\"blocking\">(function(){var u=", JSON.json(shared_url),
                ";window.__snapSharedFontsP=window.__snapSharedFontsP||fetch(u).then(function(r){return r.ok?r.json():[];}).catch(function(){return [];});window.__snapLoadSharedFonts=function(fn){return window.__snapSharedFontsP.then(function(f){return fn(f);});};})();</script>\n",
                cells_html,
            )
        end
    end
    # Hoist repeated static WasmMakie embedded font-face payloads (> 4 KB) across static cells.
    font_payloads = Dict{String,String}()
    font_counts = Dict{String,Int}()
    for pat in (
        r"const __faces\s*=\s*(\[\{\"family\":.*?\]);"s,
        r"canvas2d_load_fonts\((\[\{\"family\":.*?\])\)"s,
    )
        for m in eachmatch(pat, cells_html)
            payload = String(m.captures[1])
            length(payload) >= 4096 || continue
            font_counts[payload] = get(font_counts, payload, 0) + 1
        end
    end
    hoisted_fonts_js = IOBuffer()
    font_idx = 0
    for (payload, cnt) in font_counts
        cnt >= 2 || continue
        key = "f$(font_idx)"
        font_idx += 1
        font_payloads[payload] = key
        print(hoisted_fonts_js, "window.__snapWasmMakieFaces[", repr(key), "]=", payload, ";")
    end
    if !isempty(font_payloads)
        cells_html = replace(cells_html,
            r"const __faces\s*=\s*(\[\{\"family\":.*?\]);"s => function (whole)
                m = match(r"const __faces\s*=\s*(\[\{\"family\":.*?\]);"s, whole)
                p = m === nothing ? nothing : get(font_payloads, String(m.captures[1]), nothing)
                p === nothing ? whole : string("const __faces = (window.__snapWasmMakieFaces&&window.__snapWasmMakieFaces[", repr(p), "])||[];")
            end)
        cells_html = replace(cells_html,
            r"canvas2d_load_fonts\((\[\{\"family\":.*?\])\)"s => function (whole)
                m = match(r"canvas2d_load_fonts\((\[\{\"family\":.*?\])\)"s, whole)
                p = m === nothing ? nothing : get(font_payloads, String(m.captures[1]), nothing)
                p === nothing ? whole : string("canvas2d_load_fonts((window.__snapWasmMakieFaces&&window.__snapWasmMakieFaces[", repr(p), "])||[])")
            end)
        cells_html = string(
            "<script data-therapy-rerun=\"blocking\">window.__snapWasmMakieFaces=window.__snapWasmMakieFaces||{};",
            String(take!(hoisted_fonts_js)), "</script>\n", cells_html,
        )
    end
    if has_wrapped_scripts[]
        cell_rt = raw"""<script data-therapy-rerun="blocking">
(function(){
  if(window.__snapMountRun)return;
  window.__snapNoopPub=function(){return undefined;};
  window.__snapGetPub=function(pub,id){var e=pub&&pub[id];if(!e)return undefined;if(e.__b64){var b=atob(e.__b64),u=new Uint8Array(b.length);for(var i=0;i<b.length;i++)u[i]=b.charCodeAt(i);return u;}return e.v;};
  window.__snapHtml=function(strings){
    var values=Array.prototype.slice.call(arguments,1);
    var t=document.createElement('template');
    var slots=[],out='';
    for(var i=0;i<strings.length;i++){out+=strings[i];if(i<values.length){var v=values[i];if(v instanceof Node){var k='__snap_slot_'+slots.length;slots.push([k,v]);out+='<span data-snap-slot="'+k+'"></span>';}else if(v!=null){out+=String(v);}}}
    t.innerHTML=out;
    for(var j=0;j<slots.length;j++){var ph=t.content.querySelector('[data-snap-slot="'+slots[j][0]+'"]');if(ph)ph.replaceWith(slots[j][1]);}
    var nodes=Array.from(t.content.childNodes).filter(function(n){return !(n.nodeType===3&&!n.textContent.trim());});
    return nodes.length===1?nodes[0]:t.content;
  };
  const Generators=window.Generators||(window.Generators={input:function(el){
    var first=true,waiter=null;
    var read=function(){if(el.type==='checkbox')return el.checked;if(el.type==='range'||el.type==='number')return Number(el.value);return el.value;};
    el.addEventListener('input',function(){if(waiter){var w=waiter;waiter=null;w(read());}});
    return{next:function(){return{value:first?(first=false,Promise.resolve(read())):new Promise(function(r){waiter=r;})};}};
  }});
  window.__snapGenerators=Generators;
  window.__snapMountRun=function(currentScript,__run){
    var __mount=function(v){if(v instanceof Node&&currentScript&&currentScript.isConnected)currentScript.replaceWith(v);};
    var __go=function(){Promise.resolve(__run.call(undefined)).then(__mount).catch(function(e){console.error(e);});};
    document.readyState==="loading"?document.addEventListener("DOMContentLoaded",__go):__go();
  };
})();
</script>
"""
        cells_html = cell_rt * cells_html
    end
    # ─── Table of Contents — a ~1-1 port of PlutoUI.TableOfContents(aside=true) ───
    # Same DOM (`nav.plutoui-toc.aside.indent` > header[toggle×2 + title] + section),
    # same CSS (auto-derived into pluto-base.css → PLUTO_OUTPUT_CSS, re-themed to
    # DaisyUI tokens), and a faithful-but-vanilla port of PlutoUI's toc_js: depth-3
    # heading scan with after-H* nesting, click-toggle collapse, smooth-scroll on row
    # click, scroll-spy via two IntersectionObservers (the "on top half of viewport"
    # highlight rule from PlutoUI), and the small-screen auto-hide. `data-embedded`
    # tells the CSS/JS this instance lives inside the docs column (vs a standalone
    # page) so it positions sensibly and starts collapsed instead of floating over
    # the docs chrome. Renders only when the notebook used PlutoUI.TableOfContents.
    #
    # NOTE: kept dependency-free (native scrollIntoView, no smooth-scroll-into-view
    # lib) and resilient to our reactive island re-renders (a MutationObserver +
    # delayed rebuilds repopulate the rows once cell output mounts).
    toc_html = has_toc ? (embedded -> string(
        "<nav class=\"plutoui-toc aside indent",
        embedded ? " toc-embedded\" data-embedded=\"1\" aria-label=\"Notebook table of contents\">" : "\" aria-label=\"Table of contents\">",
        raw"""
  <header>
    <span class="toc-toggle open-toc" role="button" tabindex="0" aria-label="Collapse notebook contents"></span>
    <span class="toc-toggle closed-toc" role="button" tabindex="0" aria-label="Expand notebook contents"></span>
    <span class="toc-title">Table of Contents</span>
  </header>
  <section></section>
</nav>
<script data-therapy-rerun>
(function () {
  function init() {
    var navs = document.querySelectorAll(".plutoui-toc");
    if (!navs.length) return;
    navs.forEach(function (nav) {
      if (nav.__pl_toc_init) return; nav.__pl_toc_init = true;
      var section = nav.querySelector("section");
      var embedded = nav.hasAttribute("data-embedded");
      var lifecycle = new AbortController();
      var mutationObserver = null;
      var timers = [];
      var rafId = null;
      function later(fn, ms) {
        var id = setTimeout(function () {
          timers = timers.filter(function (x) { return x !== id; });
          if (!lifecycle.signal.aborted) fn();
        }, ms);
        timers.push(id); return id;
      }
      // the notebook root this ToC belongs to (its nearest .snap-notebook, else <main>,
      // else the document) — keeps the heading scan & scroll-spy strictly scoped.
      var root = (nav.closest && nav.closest(".snap-notebook")) || document.querySelector("main") || document;
      var DEPTH = 3; // PlutoUI default
      var headById = {};
      var currentHeads = [];
      var headToRow = new Map();
      var activeRow = null;
      var clickLockHead = null;
      var clickIdleTimer = null;
      var clickMaxTimer = null;

      function notebookScopeIndex() {
        if (!embedded || root === document) return 0;
        var all = document.querySelectorAll(".snap-notebook");
        if (all.length <= 1) return 0;
        var idx = Array.prototype.indexOf.call(all, root);
        return idx >= 0 ? idx + 1 : 0;
      }

      function headerSelector() {
        var sel = [];
        for (var i = 1; i <= DEPTH; i++) { sel.push("pluto-output h" + i); }
        return sel.join(",");
      }
      function getHeaders() {
        return Array.prototype.filter.call(root.querySelectorAll(headerSelector()),
          function (el) { return !el.classList.contains("no-toc"); });
      }

      var pendingHash = location.hash ? location.hash.slice(1) : "";
      var hashRestoreToken = 0;
      var hashRestoreCancelled = false;
      function decodedHash(raw) {
        try { return decodeURIComponent(raw); } catch (_) { return raw; }
      }
      function stickyOffset() {
        var hdr = document.querySelector(".sn-topbar, header[class*='sticky']");
        if (hdr) {
          var rect = hdr.getBoundingClientRect();
          if (rect.height > 0 && rect.height < 160) return rect.height + 24;
        }
        return 88;
      }
      function scrollHeading(h, behavior) {
        // Collections put the notebook inside `.sn-main`, its own scroll pane.
        // `scrollIntoView()` also scrolls overflow:hidden ancestors such as
        // `.sn-body`, which nudges the entire notebook/sidebar shell. Move only
        // the real notebook scroller and restore the shell to its fixed origin.
        var scroller = h.closest && h.closest(".sn-main");
        if (scroller) {
          var shell = scroller.closest && scroller.closest(".sn-body");
          if (shell) shell.scrollTop = 0;
          var hr = h.getBoundingClientRect();
          var sr = scroller.getBoundingClientRect();
          var inset = 24;
          var top = scroller.scrollTop + hr.top - sr.top - inset;
          scroller.scrollTo({ top: Math.max(0, top), behavior: behavior });
        } else {
          var offset = stickyOffset();
          var targetTop = window.scrollY + h.getBoundingClientRect().top - offset;
          window.scrollTo({ top: Math.max(0, targetTop), behavior: behavior });
        }
      }
      function restoreCollectionHash(heads) {
        if (!pendingHash) return;
        var hashId = decodedHash(pendingHash);
        var target = heads.find(function (h) { return h.id === hashId; });
        if (!target || !(target.closest && target.closest(".sn-main"))) return;
        pendingHash = "";
        var token = ++hashRestoreToken;
        var apply = function () {
          if (token !== hashRestoreToken || hashRestoreCancelled) return;
          scrollHeading(target, "auto");
        };
        var afterLoad = function () {
          [0, 150, 900].forEach(function (ms) {
            later(function () { requestAnimationFrame(apply); }, ms);
          });
        };
        if (document.readyState === "complete") afterLoad();
        else window.addEventListener("load", afterLoad, { once: true, signal: lifecycle.signal });
      }

      function setActiveRow(row) {
        if (row === activeRow) return;
        if (activeRow) activeRow.classList.remove("in-view");
        activeRow = row;
        if (activeRow) {
          activeRow.classList.add("in-view");
          // Gently keep the active ToC row visible inside a scrollable ToC nav
          if (!nav.classList.contains("hide") && nav.scrollHeight > nav.clientHeight + 4) {
            var nr = nav.getBoundingClientRect();
            var rr = activeRow.getBoundingClientRect();
            if (rr.top < nr.top + 36 || rr.bottom > nr.bottom - 16) {
              var nextTop = nav.scrollTop + (rr.top - nr.top) - (nav.clientHeight * 0.35);
              nav.scrollTo({ top: Math.max(0, nextTop), behavior: "auto" });
            }
          }
        }
      }

      function releaseClickLock() {
        clickLockHead = null;
        if (clickIdleTimer !== null) { clearTimeout(clickIdleTimer); clickIdleTimer = null; }
        if (clickMaxTimer !== null) { clearTimeout(clickMaxTimer); clickMaxTimer = null; }
      }
      function armIdleRelease() {
        if (clickIdleTimer !== null) clearTimeout(clickIdleTimer);
        clickIdleTimer = later(function () { releaseClickLock(); scheduleSpy(); }, 220);
      }

      function updateActive() {
        rafId = null;
        if (!currentHeads.length) { setActiveRow(null); return; }
        if (clickLockHead && headToRow.has(clickLockHead)) {
          setActiveRow(headToRow.get(clickLockHead));
          return;
        }
        var scroller = root.closest && root.closest(".sn-main");
        var offset = scroller ? scroller.getBoundingClientRect().top + 48 : stickyOffset() + 16;
        // When multiple notebooks live on one page, only highlight headings while
        // THIS notebook intersects the active reading band.
        if (embedded && root !== document && root.getBoundingClientRect) {
          var rr = root.getBoundingClientRect();
          if (rr.bottom < offset - 20 || rr.top > window.innerHeight * 0.85) {
            setActiveRow(null);
            return;
          }
        }
        var chosen = null;
        for (var i = 0; i < currentHeads.length; i++) {
          var h = currentHeads[i];
          if (!h.isConnected) continue;
          var top = h.getBoundingClientRect().top;
          if (top <= offset) chosen = h;
          else break;
        }
        if (!chosen) chosen = currentHeads[0];
        setActiveRow(headToRow.get(chosen) || null);
      }

      function scheduleSpy() {
        if (lifecycle.signal.aborted) return;
        if (clickLockHead) { armIdleRelease(); return; }
        if (rafId !== null) return;
        rafId = window.requestAnimationFrame(updateActive);
      }

      function cleanup() {
        lifecycle.abort();
        timers.forEach(clearTimeout); timers = [];
        if (rafId !== null) { window.cancelAnimationFrame(rafId); rafId = null; }
        mutationObserver && mutationObserver.disconnect();
      }
      window.addEventListener("therapy:router:before-swap", cleanup,
        { once: true, signal: lifecycle.signal });

      var lastSig = null;
      function render() {
        var heads = getHeaders();
        var sig = heads.map(function (h) { return h.tagName + ":" + h.innerText; }).join("|");
        if (sig === lastSig) return;
        lastSig = sig;
        currentHeads = heads;
        headById = {};
        headToRow.clear();
        activeRow = null;
        var scopeIdx = notebookScopeIndex();
        var prefix = scopeIdx > 0 ? ("nb" + scopeIdx + "-") : "";
        var frag = document.createDocumentFragment();
        var last = "H1";
        heads.forEach(function (h, i) {
          var rawId = h.id || ("toc-h-" + i);
          if (prefix && rawId.indexOf(prefix) !== 0) {
            var existing = document.getElementById(rawId);
            if (existing && existing !== h && !root.contains(existing)) {
              rawId = prefix + rawId;
            } else if (!h.id) {
              rawId = prefix + rawId;
            }
          }
          if (!h.id || h.id !== rawId) h.id = rawId;
          var lvl = h.tagName; // H1..H6
          var a = document.createElement("a");
          a.className = lvl; a.href = "#" + h.id;
          a.textContent = h.innerText;
          a.addEventListener("click", function (e) {
            e.preventDefault();
            try { history.replaceState(null, "", a.getAttribute("href")); } catch (_) {}
            releaseClickLock();
            clickLockHead = h;
            setActiveRow(headToRow.get(h) || null);
            armIdleRelease();
            clickMaxTimer = later(function () { releaseClickLock(); scheduleSpy(); }, 1800);
            var reduced = window.matchMedia &&
              window.matchMedia("(prefers-reduced-motion: reduce)").matches;
            scrollHeading(h, reduced ? "auto" : "smooth");
          });
          var row = document.createElement("div");
          row.className = "toc-row " + lvl + " after-" + last;
          row.appendChild(a);
          frag.appendChild(row);
          headById[h.id] = row;
          headToRow.set(h, row);
          last = lvl;
        });
        section.replaceChildren(frag);
        restoreCollectionHash(heads);
        scheduleSpy();
      }

      function toggleNav(e) {
        e.stopImmediatePropagation();
        nav.__pl_user_toggled = true;
        nav.classList.toggle("hide");
      }
      nav.addEventListener("click", function (e) {
        var t = e.target.closest && e.target.closest(".toc-toggle");
        if (t) toggleNav(e);
      }, { signal: lifecycle.signal });
      nav.addEventListener("keydown", function (e) {
        if (e.key !== "Enter" && e.key !== " ") return;
        var t = e.target.closest && e.target.closest(".toc-toggle");
        if (t) { e.preventDefault(); toggleNav(e); }
      }, { signal: lifecycle.signal });

      // Responsive layout: when embedded in a wide container (>= 800px / 50rem),
      // the ToC lives in its own scoped sticky right column and starts EXPANDED.
      // On narrow containers (< 800px), it flows as a tidy collapsible top bar
      // and starts collapsed so it never crowds small screens.
      function matchListener() {
        var w = (embedded && root.getBoundingClientRect ? root.getBoundingClientRect().width
                 : (document.documentElement.scrollWidth || window.innerWidth));
        var threshold = embedded ? 736 : 1000;
        var small = w < threshold;
        nav.classList.toggle("smallscreen", small);
        if (!nav.__pl_user_toggled) nav.classList.toggle("hide", small);
      }
      window.addEventListener("resize", function () { matchListener(); scheduleSpy(); }, { passive: true, signal: lifecycle.signal });
      var scrollTarget = (root.closest && root.closest(".sn-main")) || window;
      scrollTarget.addEventListener("scroll", scheduleSpy, { passive: true, signal: lifecycle.signal });
      window.addEventListener("scrollend", function () {
        if (clickLockHead) { releaseClickLock(); scheduleSpy(); }
      }, { passive: true, signal: lifecycle.signal });
      ["wheel", "touchstart"].forEach(function (ev) {
        window.addEventListener(ev, function () {
          hashRestoreCancelled = true; ++hashRestoreToken;
          if (clickLockHead) { releaseClickLock(); scheduleSpy(); }
        }, { passive: true, signal: lifecycle.signal });
      });
      window.addEventListener("keydown", function (e) {
        if (["ArrowDown","ArrowUp","PageDown","PageUp","Home","End"," "].indexOf(e.key) >= 0) {
          hashRestoreCancelled = true; ++hashRestoreToken;
          if (clickLockHead) { releaseClickLock(); scheduleSpy(); }
        }
      }, { signal: lifecycle.signal });
      window.addEventListener("hashchange", function () {
        pendingHash = location.hash ? location.hash.slice(1) : "";
        hashRestoreCancelled = false;
        restoreCollectionHash(getHeaders());
        scheduleSpy();
      }, { signal: lifecycle.signal });

      render();
      [100, 1000, 3000].forEach(function (ms) { later(render, ms); });
      var cellsArea = (root.querySelector && root.querySelector(".snap-cells")) ||
                      (root.querySelector && root.querySelector("main")) ||
                      (root === document ? null : root);
      if ("MutationObserver" in window && cellsArea && !cellsArea.contains(nav)) {
        var deb = null;
        mutationObserver = new MutationObserver(function () {
          clearTimeout(deb); deb = later(render, 200);
        });
        mutationObserver.observe(cellsArea, { childList: true, subtree: true });
      }
      matchListener();
    });
  }
  document.readyState === "loading"
    ? document.addEventListener("DOMContentLoaded", init) : init();
})();
</script>
""")) : (_ -> "")
    enc_islands_dirname = islands_dirname === nothing ? nothing : _url_path_segment(islands_dirname)
    shim_tag = enc_islands_dirname === nothing ? "" : string(
        _file_protocol_warning_script(),
        "<script data-therapy-rerun=\"blocking\" src=\"", enc_islands_dirname, "/shim.js\"></script>",
    )
    wiring = raw"""
<script data-therapy-rerun>
(function () {
  const root = (document.currentScript && document.currentScript.closest(".snap-notebook")) || document;
  const lifecycle = new AbortController();
  let waitTimer = null;
  window.addEventListener("therapy:router:before-swap", function () {
    lifecycle.abort();
    if (waitTimer !== null) clearTimeout(waitTimer);
  }, { once: true, signal: lifecycle.signal });
  function findHolder(b) {
    let el = b.firstElementChild;
    while (el && (el.tagName === "STYLE" || el.tagName === "SCRIPT" || el.tagName === "LINK")) {
      el = el.nextElementSibling;
    }
    return el;
  }
  function collectBonds() {
    const vals = {};
    root.querySelectorAll("bond[def]").forEach(function (b) {
      const inputs = Array.from(b.querySelectorAll("input,select,textarea"));
      const valueInputs = inputs.filter(function (inp) {
        return inp.type !== "submit" && inp.type !== "reset";
      });
      const holder = findHolder(b);
      if (!inputs.length) {
        if (holder && holder.value !== undefined) vals[b.getAttribute("def")] = ArrayBuffer.isView(holder.value) ? Array.from(holder.value) : holder.value;
        return;
      }
      function inputValue(inp) {
        const t = inp.type;
        // Match the shim's value_tree contract per input type: numbers as Number,
        // empty/NaN numeric fields as undefined (deferring to group initial),
        // checkbox as Boolean, and date/time inputs as {__pluto_date_ms: epochMs}.
        if (t === "range" || t === "number") {
          if (inp.value === "") return undefined;
          const n = Number(inp.value);
          return Number.isNaN(n) ? undefined : n;
        }
        else if (t === "button") {
          const bh = findHolder(b);
          return bh && bh.value !== undefined ? bh.value : 0;
        }
        else if (t === "checkbox") return inp.checked;
        else if (t === "date" || t === "datetime-local" || t === "month" || t === "week" || t === "time")
          return Number.isNaN(inp.valueAsNumber) ? undefined : { __pluto_date_ms: inp.valueAsNumber };
        else if (inp instanceof HTMLSelectElement && inp.multiple)
          return Array.from(inp.selectedOptions, function (o) { return o.value; });
        return inp.value;
      }
      function collapseRadios(list) {
        const fields = [];
        const radioByName = new Map();
        for (let i = 0; i < list.length; i++) {
          const inp = list[i];
          if (inp.type === "radio") {
            const gname = inp.name || "__anon_radio";
            let grp = radioByName.get(gname);
            if (!grp) {
              grp = { isRadioGroup: true, inputs: [] };
              radioByName.set(gname, grp);
              fields.push(grp);
            }
            grp.inputs.push(inp);
          } else {
            fields.push({ isRadioGroup: false, input: inp });
          }
        }
        return fields;
      }
      function fieldValue(f) {
        if (f.isRadioGroup) {
          const checked = f.inputs.find(function (inp) { return inp.checked; });
          return checked ? checked.value : f.inputs[0].value;
        }
        return inputValue(f.input);
      }
      const holderIsInput = holder && holder.matches("input,select,textarea,button");
      const holderVal = holder && !holderIsInput && holder.value !== undefined
        ? (ArrayBuffer.isView(holder.value) ? Array.from(holder.value) : holder.value)
        : undefined;
      if (holderVal !== undefined) {
        vals[b.getAttribute("def")] = holderVal;
      } else {
        const fields = collapseRadios(valueInputs);
        vals[b.getAttribute("def")] = fields.length === 1 ? fieldValue(fields[0]) : fields.map(fieldValue);
      }
    });
    return vals;
  }
  function activeRenderAll() {
    return (root !== document && root.__pi_renderAll) || window.__pi_renderAll;
  }
  async function rerender(dirtyBond) {
    if (lifecycle.signal.aborted || !root.isConnected) return;
    var fn = activeRenderAll();
    if (fn) { try { await fn(collectBonds(), dirtyBond || null); } catch (e) { console.warn(e); } }
  }
  let pendingBond = null;
  let microtaskQueued = false;
  function scheduleRerender(bond) {
    const def = bond ? bond.getAttribute("def") : null;
    if (def) pendingBond = def;
    if (microtaskQueued) return;
    microtaskQueued = true;
    queueMicrotask(function () {
      const dirty = pendingBond;
      pendingBond = null;
      microtaskQueued = false;
      rerender(dirty);
    });
  }
  document.addEventListener("input", function (e) {
    var bond = e.target.closest && e.target.closest("bond[def]");
    if (bond && root.contains(bond)) scheduleRerender(bond);
  }, { capture: true, signal: lifecycle.signal });
  document.addEventListener("change", function (e) {
    var bond = e.target.closest && e.target.closest("bond[def]");
    if (bond && root.contains(bond)) scheduleRerender(bond);
  }, { capture: true, signal: lifecycle.signal });
  // Pluto's Button dispatches a non-bubbling `input` event on its wrapper and
  // stops click propagation at the button. Capture the click on <button> or
  // <input type="button"> and schedule via queueMicrotask after widget handlers run.
  document.addEventListener("click", function (e) {
    var btn = e.target.closest && e.target.closest('bond[def] input[type="button"], bond[def] button');
    if (btn && btn.type !== "submit" && btn.type !== "reset") {
      var bond = btn.closest("bond[def]");
      if (bond && root.contains(bond)) scheduleRerender(bond);
    }
  }, { capture: true, signal: lifecycle.signal });
  (function wait() {
    if (lifecycle.signal.aborted || !root.isConnected) return;
    activeRenderAll() ? rerender(null) : (waitTimer = setTimeout(wait, 50));
  })();
})();
</script>
"""
    # Pluto-faithful math: KaTeX 0.11.1 (same version Pluto ships) rendering every
    # `.tex` element — inline `<span class="tex">$…$</span>` AND display
    # `<p class="tex">$$…$$</p>`. Re-runs after reactive re-renders via a
    # MutationObserver (the dataset.r guard prevents re-processing / loops).
    katex_js = raw"""
<script data-therapy-rerun>
(function () {
  const root = (document.currentScript && document.currentScript.closest(".snap-notebook")) || document;
  const lifecycle = new AbortController();
  let waitTimer = null;
  let observer = null;
  window.addEventListener("therapy:router:before-swap", function () {
    lifecycle.abort();
    if (waitTimer !== null) clearTimeout(waitTimer);
    if (observer) observer.disconnect();
  }, { once: true, signal: lifecycle.signal });
  function render() { root.querySelectorAll(".tex").forEach(function (s) {
    if (s.dataset.r || s.querySelector('.katex')) { s.dataset.r = '1'; return; }
    var t = s.textContent.trim();
    var disp = t.indexOf("$$") === 0;
    t = t.replace(/^\$\$?/, "").replace(/\$\$?$/, "");
    try { katex.render(t, s, { displayMode: disp, throwOnError: false }); s.dataset.r = "1"; } catch (e) {}
  }); }
  (function wait() {
    if (lifecycle.signal.aborted || !root.isConnected) return;
    window.katex ? render() : (waitTimer = setTimeout(wait, 80));
  })();
  observer = new MutationObserver(function () { window.katex && render(); });
  observer.observe(root, { childList: true, subtree: true });
})();
</script>
"""
    # Julia syntax highlighting for shown code cells, using the SAME Lezer-Julia parser
    # Pluto highlights with (@plutojl/lezer-julia + @lezer/highlight) loaded client-side
    # as ES modules. Walks the parse tree, wraps tokens in tok-* spans (styled above).
    # Degrades gracefully to plain (escaped) code if the modules fail to load.
    hl_js = raw"""
<script data-therapy-rerun>
(function () {
  const script = document.currentScript;
  const root = (script && script.closest(".snap-notebook")) || document;
  const lifecycle = new AbortController();
  window.addEventListener("therapy:router:before-swap", function () {
    lifecycle.abort();
  }, { once: true, signal: lifecycle.signal });
  Promise.all([
    import("https://esm.sh/@plutojl/lezer-julia@1.2.0?deps=@lezer/common@1.5.2,@lezer/highlight@1.2.3"),
    import("https://esm.sh/@lezer/highlight@1.2.3?deps=@lezer/common@1.5.2"),
    import("https://esm.sh/@lezer/common@1.5.2")
  ]).then(function (modules) {
    if (lifecycle.signal.aborted || !root.isConnected) return;
    const parser = modules[0].parser;
    const highlightTree = modules[1].highlightTree;
    const classHighlighter = modules[1].classHighlighter;
    const parseMixed = modules[2].parseMixed;
    const esc = s => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
// Pluto's editor uses parseMixed so a Julia tagged/call string can be parsed by
// the language it contains. Keep that proven AST/range approach here: HTML tags,
// <script> JavaScript, and <style> CSS are highlighted without ever executing the
// source. Plain triple strings remain Julia strings.
    function htmlTag(node, read) {
  if (node.name !== "NsStringLiteral" && node.name !== "StringLiteral") return "";
  if (node.name === "NsStringLiteral" && node.firstChild)
    return read(node.firstChild.from, node.firstChild.to);
  const args = node.parent;
  const owner = args && args.name === "Arguments" ? args.parent : null;
  if (owner && owner.name === "CallExpression" && owner.firstChild)
    return read(owner.firstChild.from, owner.firstChild.to);
  if (owner && owner.name === "MacrocallExpression") {
    const macro = owner.getChild("MacroIdentifier");
    if (macro) return read(macro.from, macro.to);
  }
  return "";
    }
    const isHtmlTag = tag => tag === "html" || tag === "@htl" || tag === "HTML" || tag === "Base.HTML";
    function containsEmbeddedHtml(tree, code) {
  const cursor = tree.cursor();
  do {
    if (isHtmlTag(htmlTag(cursor.node, (from, to) => code.slice(from, to)))) return true;
  } while (cursor.next());
  return false;
    }
    let mixedParserPromise;
    function loadMixedParser() {
  return mixedParserPromise ||= import("https://esm.sh/@codemirror/lang-html@6.4.11?deps=@lezer/common@1.5.2,@lezer/highlight@1.2.3").then(({ htmlLanguage }) =>
    parser.configure({ wrap: parseMixed((cursor, input) => {
  const node = cursor.node;
  const tag = htmlTag(node, (from, to) => input.read(from, to));
  if (!isHtmlTag(tag)) return null;
  const firstDelimiter = node.getChild('"'.repeat(3)) || node.getChild('"');
  const lastDelimiter = node.lastChild;
  if (!firstDelimiter || !lastDelimiter) return null;
  const from = firstDelimiter.to, to = Math.min(lastDelimiter.from, input.length);
  if (from >= to) return null;
  const overlay = [];
  let start = from;
  if (node.firstChild) {
    const child = node.firstChild.cursor();
    do {
      if (start < child.from) overlay.push({ from: start, to: child.from });
      start = child.to;
    } while (child.nextSibling());
  }
  if (start < to) overlay.push({ from: start, to });
  return { parser: htmlLanguage.parser, overlay };
    }) })
  );
    }
    async function hl(code) {
  const juliaTree = parser.parse(code);
  const tree = containsEmbeddedHtml(juliaTree, code) ? (await loadMixedParser()).parse(code) : juliaTree;
  let out = "", pos = 0;
  highlightTree(tree, classHighlighter, (from, to, cls) => {
    if (from > pos) out += esc(code.slice(pos, from));
    out += '<span class="' + cls + '">' + esc(code.slice(from, to)) + '</span>'; pos = to;
  });
  out += esc(code.slice(pos)); return out;
    }
    root.querySelectorAll("code.pl-jl:not([data-snapshot-highlighted])").forEach(async el => {
      if (lifecycle.signal.aborted || !el.isConnected) return;
      try {
        el.innerHTML = await hl(el.textContent);
        if (!lifecycle.signal.aborted && el.isConnected) el.dataset.snapshotHighlighted = "1";
      } catch (e) { if (!lifecycle.signal.aborted) console.warn("pl-hl", e); }
    });
  }).catch(function (e) {
    if (!lifecycle.signal.aborted) console.warn("pl-hl", e);
  });
})();
</script>
"""
    # Layer-2 styling: DEFAULT to DaisyUI — the SAME design language as the snapshot
    # dashboard + collection shells (data-theme + pinned DaisyUI themes + per-theme
    # --color-* tokens). One `data-theme` swap reskins chrome AND the notebook's Pluto
    # cells together; the Worker can override data-theme at serve time (zero rebuild).
    # Pluto's standard pieces map to NAMED, token-themed components (admonition→pl-alert,
    # code→pl-code, table→pl-table) — pretty by default + instantly theme-swappable.
    dui_css = raw"""
:root{--pl-muted:color-mix(in oklab,var(--color-base-content) 60%,transparent)}
body{font-family:var(--system-ui-font-stack,ui-sans-serif,system-ui,-apple-system,'Segoe UI',sans-serif);max-width:768px;margin:0 auto;padding:2rem 1rem;line-height:1.65;color:var(--color-base-content);background:var(--color-base-100)}
/* Pluto's tree/table/code use white-space:pre (no wrap); the output box must
   scroll horizontally so wide content (long arrays, wide tables, long inline
   math) stays inside the cell column instead of bleeding off-page — exactly
   how Pluto's own cell output behaves. */
pluto-output{display:block;overflow-x:auto;overflow-y:visible}
.cell{margin:1.1rem 0}
.wasmmakie-island,.snap-reactive canvas{max-width:100%;height:auto}
input[type=range]{accent-color:var(--color-primary);width:15rem;vertical-align:middle}
select,input[type=number]{accent-color:var(--color-primary)}
bond{display:inline-block}
a{color:var(--color-primary)}
/* Tailwind's preflight deliberately removes native control chrome. Restore a clear,
   theme-aware affordance for raw HTML controls whose authors did not claim styling
   ownership with a class, inline style, or data-snapshot-unstyled. Pluto commonly
   places HTML-literal controls below transparent <div> / <bond> wrappers, so this is
   intentionally descendant-scoped rather than direct-child-scoped. The final :not()
   prevents the fallback from crossing into an authored component wrapper. */
:where(pluto-output[data-mime="text/html"]) :where(button,input:not([type]),input[type="button"],input[type="submit"],input[type="reset"],input[type="text"],input[type="number"],input[type="email"],input[type="search"],input[type="url"],input[type="password"],select,textarea):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)){
  box-sizing:border-box;font:inherit;color:var(--color-base-content);background:var(--color-base-100);border:1px solid var(--color-base-300);border-radius:var(--radius-field,.5rem)
}
:where(pluto-output[data-mime="text/html"]) :where(button,input[type="button"],input[type="submit"],input[type="reset"]):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)){
  display:inline-flex;align-items:center;justify-content:center;min-height:2.5rem;padding:.55rem .9rem;font-weight:600;line-height:1.2;cursor:pointer;background:var(--color-primary);color:var(--color-primary-content);border-color:var(--color-primary)
}
:where(pluto-output[data-mime="text/html"]) :where(input:not([type]),input[type="text"],input[type="number"],input[type="email"],input[type="search"],input[type="url"],input[type="password"],select,textarea):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)){min-height:2.5rem;padding:.45rem .65rem}
:where(pluto-output[data-mime="text/html"]) :where(input[type="checkbox"],input[type="radio"]):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)){accent-color:var(--color-primary)}
:where(pluto-output[data-mime="text/html"]) :where(button,input[type="button"],input[type="submit"],input[type="reset"]):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)):hover:not(:disabled){background:color-mix(in oklab,var(--color-primary) 92%,var(--color-base-content));border-color:color-mix(in oklab,var(--color-primary) 92%,var(--color-base-content))}
:where(pluto-output[data-mime="text/html"]) :where(button,input,select,textarea):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)):focus-visible{outline:2px solid var(--color-primary);outline-offset:2px}
:where(pluto-output[data-mime="text/html"]) :where(button,input,select,textarea):not([class]):not([style]):not([data-snapshot-unstyled]):not(:where(pluto-output[data-mime="text/html"] :is([class],[style],[data-snapshot-unstyled]) *)):disabled{opacity:.5;cursor:not-allowed}
/* floating DaisyUI theme picker (test control): swaps <html data-theme>; because the
   ported Pluto output CSS reads DaisyUI --color-* tokens, ONE swap restyles every cell */
.snap-theme-picker{position:fixed;top:.75rem;left:.75rem;z-index:50;display:flex;align-items:center;gap:.4rem;background:var(--color-base-200);color:var(--color-base-content);border:1px solid var(--color-base-300);border-radius:.6rem;padding:.35rem .55rem;box-shadow:0 1px 4px rgba(0,0,0,.14);font-size:.8rem;line-height:1}
.snap-theme-picker select{background:var(--color-base-100);color:var(--color-base-content);border:1px solid var(--color-base-300);border-radius:.4rem;padding:.25rem .45rem;font-size:.8rem;font-family:inherit;cursor:pointer}
/* shown-code blocks = OUR Lezer-highlighted SOURCE, sit BELOW the cell's pluto-output
   (Pluto's own output CSS owns everything INSIDE pluto-output; this is the code listing) */
.pl-cell{margin:1.25rem 0}
.pl-code{background:var(--color-base-200);border-radius:.4rem;padding:.5rem .75rem;overflow-x:auto;max-width:100%;font-size:.8em;line-height:1.5;margin:.4rem 0 0}
.pl-code code{background:none;padding:0;font-size:1em;white-space:pre;font-family:var(--julia-mono-font-stack,ui-monospace,Menlo,monospace)}
/* keep wide cell content inside the notebook column (don't blow out the page):
   long code lines scroll within their block; PlutoUI multi-slider rows wrap;
   widgets/markdown never exceed the column; anything still wide scrolls in-cell.
   NOTE: these are intentionally UNPREFIXED. The standalone page has NO .snap-notebook
   wrapper (it uses <main>), and in the docs fragment the whole sheet is wrapped in
   `@scope (.snap-notebook)` — so a `.snap-notebook X` selector matched NOTHING in either
   context (the earlier 272px residual). Bare class/element selectors auto-scope under
   @scope for the fragment and stay notebook-specific (these are Pluto/PlutoUI classes)
   for the standalone page. */
pre,table,bond,.markdown,img{max-width:100%}
.slider_group_inner,.slider_group,.on_small_show,.on_big_show{flex-wrap:wrap !important;max-width:100% !important}
/* PlutoUI/combine `sidebar-left|right` parks slider columns in the PAGE MARGIN via
   `position:absolute; left:100%` (Pluto's full-width editor has room); in our narrow
   embedded column that flings them past the right edge by their own ~17rem width (the
   272px page overflow + sliders in the gutter). Flow them inline instead — `position:
   static` also neutralises the left/right/top:100% offsets (they only apply to
   positioned boxes). `.aside` is PlutoUI.combine's own margin-aside variant. */
.sidebar-left,.sidebar-right,.sidebar-bottom,.slider_group.aside,.plutoui-sidebar,.plutoui-sidebar.aside{position:static !important;left:auto !important;right:auto !important;top:auto !important;width:auto !important;max-width:100% !important;transform:none !important;box-shadow:none !important}
/* PlutoUI.aside() (margin notes / admonitions in the gutter) does the SAME trick via
   an inline cell <style>: `aside.plutoui-aside-wrapper{position:absolute;right:-11px;
   width:0}` + `> div{width:300px}` — a zero-width anchor whose 300px child spills past
   the right edge (the fractals / PlutoUI.jl 312px overflow). Flow the note inline in
   our narrow column instead: static anchor, and the child caps at the column width. */
.plutoui-aside-wrapper{position:static !important;right:auto !important;left:auto !important;width:auto !important}
.plutoui-aside-wrapper>div{width:auto !important;max-width:100% !important}
/* safety net: anything STILL wider than the column scrolls within the notebook column
   rather than pushing the page layout out (e.g. a stray fixed-width figure). */
.snap-cells,main{overflow-x:auto}
/* Lezer-Julia token highlight. These consume the same shared syntax tokens as
   Pluto/CodeMirror in PLUTO_VAR_MAP, so upstream and exported code cannot drift. */
.tok-keyword,.tok-controlKeyword,.tok-definitionKeyword,.tok-moduleKeyword,.tok-operatorKeyword{color:var(--snapshot-syntax-keyword)}
.tok-comment,.tok-lineComment,.tok-blockComment{color:var(--pl-muted);font-style:italic}
.tok-string,.tok-character,.tok-special{color:var(--snapshot-syntax-string)}
.tok-number,.tok-integer,.tok-float,.tok-bool,.tok-atom,.tok-constant{color:var(--snapshot-syntax-number)}
.tok-typeName{color:var(--snapshot-syntax-type)}
.tok-macroName{color:var(--snapshot-syntax-macro)}
.tok-function,.tok-definition{color:var(--snapshot-syntax-function)}
.tok-operator,.tok-arithmeticOperator,.tok-compareOperator,.tok-logicOperator,.tok-derefOperator,.tok-typeOperator{color:var(--color-base-content);opacity:.8}
/* ── SCOPED EMBEDDED ToC: strictly contained inside its own `.snap-notebook`
   container — NEVER `position: fixed` escaping to the viewport edge. That lets
   multiple notebooks on one page each carry their own sticky PlutoUI ToC alongside
   a page-level host ToC with zero collision and zero overlap. */
:scope[data-has-toc="1"]{container-type:inline-size;container-name:snap-notebook}
.snap-toc-layout{display:flex;flex-direction:column;gap:1.25rem;min-width:0}
.snap-toc-layout>.snap-cells{min-width:0}
.plutoui-toc.toc-embedded.aside{
  position:static !important;
  top:auto !important;
  right:auto !important;
  left:auto !important;
  width:100% !important;
  max-height:none;
  z-index:1;
  transform:none !important;
  transition:none !important;
  box-shadow:none !important;
  background:color-mix(in oklab,var(--color-base-200) 65%,transparent);
  border:1px solid var(--color-base-300);
  border-radius:.75rem;
  padding:.65rem .85rem;
  overflow:visible
}
.plutoui-toc.toc-embedded.aside.smallscreen:not(.hide){box-shadow:none !important}
.plutoui-toc.toc-embedded.aside.hide{
  transform:none !important;
  color:var(--pluto-output-color) !important;
  padding:.5rem .85rem
}
.plutoui-toc.toc-embedded.aside header{
  position:static;
  background:transparent;
  font-size:.75rem;
  font-weight:600;
  letter-spacing:.04em;
  text-transform:uppercase;
  color:color-mix(in oklab,var(--color-base-content) 60%,transparent);
  padding:0;
  margin:0 0 .5rem 0;
  gap:.45rem
}
.plutoui-toc.toc-embedded.aside.hide header{margin:0}
.plutoui-toc.toc-embedded.aside .toc-toggle{
  padding:.25rem;
  margin:0;
  border-radius:.35rem;
  color:inherit;
  opacity:.72
}
.plutoui-toc.toc-embedded.aside .toc-toggle:hover{
  opacity:1;
  background:color-mix(in oklab,var(--color-base-content) 8%,transparent)
}
.plutoui-toc.toc-embedded.aside section{
  display:flex;
  flex-direction:column;
  gap:.125rem;
  border-left:1px solid var(--color-base-300);
  padding:0;
  margin:0
}
.plutoui-toc.toc-embedded.aside section .toc-row{
  white-space:normal !important;
  overflow:visible !important;
  text-overflow:clip !important;
  padding:0 !important;
  margin:0 0 0 -1px !important;
  border-radius:0 !important;
  border-left:2px solid transparent !important;
  background:transparent !important;
  transition:color .14s ease,border-color .14s ease
}
.plutoui-toc.toc-embedded.aside section .toc-row.H1{margin-top:.3rem !important}
.plutoui-toc.toc-embedded.aside section .toc-row.H1:first-child{margin-top:0 !important}
.plutoui-toc.toc-embedded.aside section a{
  display:block;
  padding:.26rem 0 .26rem .85rem !important;
  font-size:.8125rem;
  font-weight:500 !important;
  line-height:1.4;
  color:color-mix(in oklab,var(--color-base-content) 56%,transparent);
  overflow-wrap:break-word;
  text-decoration:none;
  background:transparent !important
}
.plutoui-toc.toc-embedded.aside section a:hover{
  color:var(--color-base-content) !important;
  font-weight:500 !important;
  background:transparent !important
}
.plutoui-toc.toc-embedded.aside section .toc-row.in-view{
  background:transparent !important;
  border-left-color:var(--color-primary) !important
}
.plutoui-toc.toc-embedded.aside section .toc-row.in-view a{
  color:var(--color-primary) !important;
  font-weight:500 !important
}
.plutoui-toc.toc-embedded.indent section .after-H2 a,
.plutoui-toc.toc-embedded.indent section .after-H3 a{padding-left:.85rem !important}
.plutoui-toc.toc-embedded.indent section a.H1{padding-left:.85rem !important;line-height:1.4}
.plutoui-toc.toc-embedded.indent section a.H2{padding-left:1.3rem !important}
.plutoui-toc.toc-embedded.indent section a.H3{padding-left:1.75rem !important}
@container snap-notebook (min-width: 46rem){
  .snap-toc-layout{
    display:grid;
    grid-template-columns:minmax(0,1fr) 12.75rem;
    gap:1.5rem;
    align-items:start
  }
  .snap-toc-layout>.snap-cells{grid-column:1;grid-row:1}
  .snap-toc-layout>.plutoui-toc.toc-embedded.aside{
    grid-column:2;
    grid-row:1;
    position:sticky !important;
    top:var(--snapshot-toc-top,5.25rem) !important;
    max-height:var(--snapshot-toc-max-height,calc(100vh - 6.75rem));
    overflow-y:auto;
    background:transparent;
    border:none;
    border-radius:0;
    padding:.1rem 0 .5rem 0
  }
  .snap-toc-layout>.plutoui-toc.toc-embedded.aside.hide{
    padding:.1rem 0 .25rem 0
  }
}
/* Dark-mode filter for PlutoUI's black SVG toggle icon */
:scope:is([data-theme="fun-dark"],[data-theme="classic-dark"],[data-theme="dark"],[data-theme="synthwave"],[data-theme="halloween"],[data-theme="forest"],[data-theme="aqua"],[data-theme="black"],[data-theme="luxury"],[data-theme="dracula"],[data-theme="business"],[data-theme="night"],[data-theme="coffee"],[data-theme="dim"],[data-theme="sunset"],[data-theme="abyss"]) .plutoui-toc .toc-toggle::before{filter:invert(1) opacity(.78)}
.pl-plain{
  font-family:var(--julia-mono-font-stack,ui-monospace,Menlo,monospace);
  font-size:.82rem;
  line-height:1.45;
  overflow-x:auto;
  margin:0;
  padding:.5rem .75rem;
  border-radius:.4rem;
  background:color-mix(in oklab,var(--color-base-200) 75%,transparent)
}
"""
    _dark_themes = "[data-theme=\"fun-dark\"],[data-theme=\"classic-dark\"],[data-theme=\"dark\"],[data-theme=\"synthwave\"],[data-theme=\"halloween\"],[data-theme=\"forest\"],[data-theme=\"aqua\"],[data-theme=\"black\"],[data-theme=\"luxury\"],[data-theme=\"dracula\"],[data-theme=\"business\"],[data-theme=\"night\"],[data-theme=\"coffee\"],[data-theme=\"dim\"],[data-theme=\"sunset\"],[data-theme=\"abyss\"]"
    _strip_css_comments(css::AbstractString) = replace(String(css), r"/\*.*?\*/"s => "")
    pluto_css = _strip_css_comments(PLUTO_OUTPUT_CSS)
    classic_themes_min = _strip_css_comments(CLASSIC_THEMES_CSS)
    dui_css_clean = _strip_css_comments(dui_css)
    # Pluto trees are click-to-expand/collapse — wire the same toggle on the caret.
    tree_js = raw"""
<script data-therapy-rerun>
(function () {
const root = (document.currentScript && document.currentScript.closest(".snap-notebook")) || document;
const lifecycle = new AbortController();
window.addEventListener("therapy:router:before-swap", function () { lifecycle.abort(); },
  { once: true, signal: lifecycle.signal });
document.addEventListener("click", function (e) {
  if (!e.target.closest) return;
  var pre = e.target.closest("pluto-tree > pluto-tree-prefix");
  if (pre && root.contains(pre) && pre.parentElement) pre.parentElement.classList.toggle("collapsed");
}, { signal: lifecycle.signal });
})();
</script>
"""
    # Floating theme picker (TEST control). Sets <html data-theme>; the ported Pluto
    # CSS reads DaisyUI --color-* tokens so one swap restyles the WHOLE notebook.
    # classic-light/classic-dark are our custom themes (1:1 Pluto palettes, tokens
    # inlined via CLASSIC_THEMES_CSS); the rest are DaisyUI 5 built-ins (themes.css
    # is already loaded in <head>). Choice persists in localStorage.
    # Standalone pages render it; embedded-in-a-host (docs) pass theme_picker=false
    # so the HOST app's single picker drives every notebook (same-origin iframe).
    picker_block = theme_picker ? raw"""
<div class="snap-theme-picker">
  <span aria-hidden="true">🎨</span>
  <select id="snap-theme-select" aria-label="Theme" onchange="__piSetTheme(this.value)">
    <optgroup label="Snapshot fun">
      <option value="fun-light">fun-light</option>
      <option value="fun-dark">fun-dark</option>
    </optgroup>
    <optgroup label="Snapshot classic (Pluto palette)">
      <option value="classic-light">classic-light</option>
      <option value="classic-dark">classic-dark</option>
    </optgroup>
    <optgroup label="DaisyUI">
      <option value="light">light</option>
      <option value="dark">dark</option>
      <option value="cupcake">cupcake</option>
      <option value="bumblebee">bumblebee</option>
      <option value="emerald">emerald</option>
      <option value="corporate">corporate</option>
      <option value="synthwave">synthwave</option>
      <option value="retro">retro</option>
      <option value="cyberpunk">cyberpunk</option>
      <option value="valentine">valentine</option>
      <option value="halloween">halloween</option>
      <option value="garden">garden</option>
      <option value="forest">forest</option>
      <option value="aqua">aqua</option>
      <option value="lofi">lofi</option>
      <option value="pastel">pastel</option>
      <option value="fantasy">fantasy</option>
      <option value="wireframe">wireframe</option>
      <option value="black">black</option>
      <option value="luxury">luxury</option>
      <option value="dracula">dracula</option>
      <option value="cmyk">cmyk</option>
      <option value="autumn">autumn</option>
      <option value="business">business</option>
      <option value="acid">acid</option>
      <option value="lemonade">lemonade</option>
      <option value="night">night</option>
      <option value="coffee">coffee</option>
      <option value="winter">winter</option>
      <option value="dim">dim</option>
      <option value="nord">nord</option>
      <option value="sunset">sunset</option>
    </optgroup>
  </select>
</div>
<script>
function __piSetTheme(t){document.documentElement.setAttribute('data-theme',t);try{localStorage.setItem('snap-theme',t);}catch(e){}}
(function(){var sel=document.getElementById('snap-theme-select');if(sel)sel.value=document.documentElement.getAttribute('data-theme')||'fun-light';})();
</script>
""" : ""
    if fragment
        # NATIVE INLINE COMPONENT: semantic notebook DOM + @scope-isolated CSS,
        # export-time-rendered cells, and the island shim/wiring. Public fragments
        # include their dependency tags by default. Snapshot-owned collection/docs hosts opt into
        # `fragment_dependencies=:host` so document-global resources are loaded
        # once rather than duplicated for every notebook. The root advertises the
        # pinned contract in either mode for tooling and diagnostics.
        # assets_base makes the shim src absolute & base-aware (a placeholder the
        # host rewrites per base_path).
        scoped = string(dui_css_clean, "\n", pluto_css)
        # Rewrite document-root selectors into the component scope. Do the
        # combined selector first, then individual selector tokens. These patterns
        # are intentionally selector-shaped (look ahead to `{`/attributes), so
        # prose, URLs, and property values are untouched.
        scoped = replace(scoped, r"\bhtml\s*,\s*body\b" => ":scope")
        scoped = replace(scoped, r"(?<![-\w])(?:html|body)(?=\s*\{)" => ":scope")
        scoped = replace(scoped, r":root(?=\s*(?:\[|\{|:|\.))" => ":scope")
        # the notebook inherits the host's DaisyUI theme; flow transparently into the
        # page (no card/box bg) so it reads as native content, not an embed.
        scoped = string(scoped, "\n:scope{background:transparent;max-width:none;padding:0;margin:0}")
        frag_css = string("@scope (.snap-notebook) {\n", scoped, "\n}")
        # Custom Snapshot themes live in CLASSIC_THEMES_CSS rather than DaisyUI's
        # CDN sheet. Emit unscoped host->fragment theme blocks AND dark-mode ToC
        # toggle inversion selectors once outside `@scope` (no duplicate inside @scope).
        frag_theme_css = replace(classic_themes_min,
            r":root\[data-theme=\"([^\"]+)\"\],\s*\[data-theme=\"\1\"\]" =>
                s":root[data-theme=\"\1\"] .snap-notebook,\n.snap-notebook[data-theme=\"\1\"]")
        frag_theme_css = string(frag_theme_css, "\n",
            ":root:is(", _dark_themes, ") .snap-notebook .plutoui-toc .toc-toggle::before,",
            ".snap-notebook:is(", _dark_themes, ") .plutoui-toc .toc-toggle::before{filter:invert(1) opacity(.78)}")
        # Fail loudly if future upstream formatting defeats the scoper. Theme
        # selectors are emitted separately above; the component block itself must
        # never retain a document-root selector.
        scoped_audit = replace(scoped, r"/\*.*?\*/"s => "")
        occursin(r"(^|[},])\s*(?:html|body|:root)\b"m, scoped_audit) &&
            error("fragment CSS contains an unscoped document selector")
        frag_shim = enc_islands_dirname === nothing ? "" : string(
            _file_protocol_warning_script(),
            "<script data-therapy-rerun=\"blocking\" src=\"", assets_base, "/", enc_islands_dirname, "/shim.js\"></script>",
        )
        fragment_resources = fragment_dependencies === :inline ? string(
            "<link rel=\"stylesheet\" href=\"https://cdn.jsdelivr.net/npm/daisyui@5.6.2/themes.css\">\n",
            "<link rel=\"stylesheet\" href=\"https://cdn.jsdelivr.net/npm/katex@0.11.1/dist/katex.min.css\">\n",
            "<script defer data-therapy-rerun src=\"https://cdn.jsdelivr.net/npm/katex@0.11.1/dist/katex.min.js\"></script>\n",
        ) : ""
        # Embedded fragments inherit the host's theme. Standalone notebook
        # preference belongs to the standalone document only; restoring it on
        # this nearer scope would override a Therapy/Astro/etc. host theme.
        # the EMBEDDED ToC lives INSIDE .snap-notebook so the @scope'd Pluto ToC CSS
        # styles it; data-embedded makes it position sensibly + start collapsed.
        body_markup = has_toc ? string(
            "<div class=\"snap-toc-layout\">\n",
            toc_html(true), "\n",
            "<div class=\"snap-cells\">\n", cells_html, "</div>\n",
            "</div>\n",
        ) : string(
            "<div class=\"snap-cells\">\n", cells_html, "</div>\n",
        )
        return string(
            "<div class=\"snap-notebook\"",
            has_toc ? " data-has-toc=\"1\"" : "",
            " data-snapshot-requires=\"daisyui-themes@5.6.2 katex@0.11.1\">\n",
            fragment_resources,
            "<style>\n", frag_theme_css, "\n", frag_css, "\n</style>\n",
            body_markup,
            frag_shim, "\n", wiring, "\n", katex_js, "\n", hl_js, "\n", tree_js, "\n",
            "</div>\n",
        )
    end
    standalone_toc_dark_css = string(":root:is(", _dark_themes, ") .plutoui-toc .toc-toggle::before{filter:invert(1) opacity(.78)}\n")
    return string(
        "<!DOCTYPE html>\n<html lang=\"en\" data-theme=\"fun-light\">\n<head>\n<meta charset=\"utf-8\">\n",
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n",
        "<script>(function(){try{var t=localStorage.getItem('snap-theme');if(t)document.documentElement.setAttribute('data-theme',t);}catch(e){}})();</script>\n",
        "<link rel=\"stylesheet\" href=\"https://cdn.jsdelivr.net/npm/daisyui@5.6.2/themes.css\">\n",
        "<link rel=\"stylesheet\" href=\"https://cdn.jsdelivr.net/npm/katex@0.11.1/dist/katex.min.css\">\n",
        "<script defer src=\"https://cdn.jsdelivr.net/npm/katex@0.11.1/dist/katex.min.js\"></script>\n",
        "<title>", _esc(name), "</title>\n<style>\n", dui_css_clean, "\n", classic_themes_min, "\n", pluto_css, "\n", standalone_toc_dark_css,
        "</style>\n</head>\n<body>\n", picker_block, "\n", toc_html(false), "<main>\n", cells_html, "</main>\n",
        shim_tag, "\n", wiring, "\n", katex_js, "\n", hl_js, "\n", tree_js, "\n</body>\n</html>\n",
    )
end
