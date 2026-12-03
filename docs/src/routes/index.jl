() -> begin
    base = get(ENV, "SNAPDOCS_BASE", "")

    quickstart = """import Pkg
Pkg.add("Snapshot")

using Snapshot

# Export a Pluto notebook as a Therapy-ready directory with WasmGC islands.
# Pass cache_dir to skip recompiling unchanged notebooks locally or in CI.
html = export_notebook("notebook.jl"; cache_dir = ".snapshot-cache")

# Emit a portable single HTML file you can open directly from disk.
portable = export_notebook("notebook.jl"; single_file = true)

# Emit a native DOM fragment to drop straight into a Therapy.jl route.
export_notebook("notebook.jl"; fragment = true, fragment_dependencies = :host)"""
    quickstart_html = sprint(
        show,
        MIME("text/html"),
        Main.JuliaSyntaxHighlighting.highlight(quickstart),
    )

    feature(icon_svg, title, body) = Div(:class => "sn-card p-6 space-y-3",
        Div(:class => "w-10 h-10 rounded-xl bg-primary/10 text-primary flex items-center justify-center", RawHtml(icon_svg)),
        H3(:class => "sn-display text-lg font-semibold text-base-content", title),
        P(:class => "text-sm text-base-content/65 leading-relaxed", body))

    toc_sections = [
        ("overview", "Overview"),
        ("quickstart", "Quickstart"),
        ("highlights", "Why Snapshot"),
    ]

    PageWithTOC(toc_sections,
        Div(:class => "space-y-16",
            # Hero
            Div(:id => "overview", :class => "scroll-mt-24 space-y-6 pt-4",
                H1(:class => "sn-display text-4xl sm:text-5xl md:text-6xl font-semibold text-base-content leading-tight",
                    "Pluto notebooks, ",
                    Span(:class => "text-primary", "live as Therapy components.")),
                P(:class => "text-lg text-base-content/65 max-w-2xl leading-relaxed",
                    "Compile a ",
                    A(:href => "https://plutojl.org", :target => "_blank", :rel => "noopener noreferrer", :class => "link link-primary", "Pluto.jl"),
                    " notebook's ", Code(:class => "sn-mono text-primary", "@bind"),
                    " cells to WebAssembly via ",
                    A(:href => "https://github.com/GroupTherapyOrg/WasmTarget.jl", :target => "_blank", :rel => "noopener noreferrer", :class => "link link-primary", "WasmTarget.jl"),
                    " and host them as ", Strong("interactive islands"), " inside a lean ",
                    A(:href => "https://grouptherapyorg.github.io/Therapy.jl/", :target => "_blank", :rel => "noopener noreferrer", :class => "link link-primary", "Therapy.jl"),
                    " site: real reactive DOM, scientific Julia stdlibs in the browser, zero Julia server, and unified light/dark theming."),
                Div(:class => "flex gap-3 pt-1 flex-wrap",
                    A(:href => "$(base)/notebooks/", :class => "btn btn-primary", "Browse the Notebooks"),
                    A(:href => "$(base)/how-it-works/", :class => "btn btn-ghost", "How it works ->")),
            ),
            # Quickstart
            Div(:id => "quickstart", :class => "scroll-mt-24 space-y-4",
                H2(:class => "sn-display text-2xl font-semibold text-base-content", "Quickstart"),
                Pre(:class => "sn-code-block p-5 text-sm leading-relaxed",
                    Code(RawHtml(quickstart_html))),
                P(:class => "text-sm text-base-content/65 leading-relaxed",
                    "Use the default directory layout for static hosting and browser module caching, or pass ",
                    Code(:class => "sn-mono text-primary", "single_file = true"),
                    " to pack the runtime and WebAssembly islands into one self-contained HTML file."),
                P(:class => "text-sm text-base-content/65 leading-relaxed",
                    "At export time, the notebook runs once in Pluto. Each group of co-dependent ",
                    Code(:class => "sn-mono text-primary", "@bind"),
                    " variables compiles to a compact WasmGC module through WasmTarget.jl and is verified against real Julia re-runs before shipping. In the browser, a lightweight runtime connects plain HTML controls to those modules, with no Pluto editor bundle and no multi-megabyte session statefile.")),
            # Features
            Div(:id => "highlights", :class => "scroll-mt-24 space-y-5",
                H2(:class => "sn-display text-2xl font-semibold text-base-content", "Why Snapshot"),
                Div(:class => "grid grid-cols-1 md:grid-cols-3 gap-5",
                    feature("""<svg class="w-5 h-5" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M13 2L3 14h9l-1 8 10-12h-9l1-8z"/></svg>""",
                        "Real Julia in WebAssembly",
                        "Slider moves invoke local WasmGC calls with zero network round-trips. LinearAlgebra, Statistics, Random, matrices, native JS strings, and WasmMakie canvases run directly in the browser."),
                    feature("""<svg class="w-5 h-5" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><path d="M9 12l2 2 4-4"/><circle cx="12" cy="12" r="10"/></svg>""",
                        "Verified before shipping",
                        "Every island passes an export-time differential oracle checking byte-exact agreement with real Pluto re-runs on sampled bond values. Any unsupported cell degrades cleanly with a diagnostic card."),
                    feature("""<svg class="w-5 h-5" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><polyline points="16 18 22 12 16 6"/><polyline points="8 6 2 12 8 18"/></svg>""",
                        "Native Therapy components",
                        "No iframes. Exported fragments drop straight into Therapy.jl routes with View Transition lifecycle hooks, inherit your site's light and dark theme, and compose naturally alongside @island components.")),
            ),
        ),
    )
end
