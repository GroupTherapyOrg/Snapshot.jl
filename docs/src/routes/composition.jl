# /composition/ — Multi-notebook composition & multi-level Table of Contents showcase.
#
# Mounts THREE live, interactive Snapshot notebooks simultaneously inside a single
# Therapy page alongside a page-level Therapy TableOfContents ("On This Page"):
#   - Level 1 (Page): Therapy's right-hand sticky `On This Page` jumps between notebooks.
#   - Level 2 (Per-Notebook): Each embedded Pluto notebook keeps its own sticky
#     `PlutoUI.TableOfContents()` strictly bounded to that notebook's container,
#     with isolated heading IDs, independent scroll-spy, and independent WasmGC runtimes.

() -> begin
    base = get(ENV, "SNAPDOCS_BASE", "")

    notebooks = [
        ("nb-3d",       "surface3d_explorer",      "1. Interactive 3D Surfaces & Chaos",
         "Pure-Julia WasmMakie Axis3 wave interference surface and Lorenz strange attractor in WebAssembly, with a scoped PlutoUI table of contents."),
        ("nb-html",     "Interactivity_with_HTML", "2. Interactivity with HTML",
         "Live @bind inputs, custom HTML controls, and JavaScript widgets with an independent scoped PlutoUI table of contents."),
        ("nb-fractals", "fractals",                "3. Fractals & Julia Sets",
         "Complex sequences, PlutoImageCoordinatePicker, TwoColumn controls, and live WasmMakie Julia-set rendering — running simultaneously beside the notebooks above."),
    ]

    toc_sections = vcat(
        [("comp-overview", "Overview")],
        [(id, label) for (id, _, label, _) in notebooks],
    )

    PageWithTOC(toc_sections,
        Div(:class => "space-y-12",
            Div(:id => "comp-overview", :class => "scroll-mt-24 space-y-4",
                P(:class => "text-xs sn-mono uppercase tracking-wider text-primary", "Multi-Level ToC & Multi-Island Stress Test"),
                H1(:class => "sn-display text-3xl sm:text-4xl font-semibold text-base-content leading-tight",
                    "Multiple notebooks on one Therapy page"),
                P(:class => "text-base text-base-content/70 leading-relaxed max-w-3xl",
                    "Every exported Snapshot fragment is a self-contained component: its CSS is isolated under ",
                    Code(:class => "sn-mono text-primary text-xs", "@scope (.snap-notebook)"),
                    ", its WasmGC runtime is registered per notebook root, and its ",
                    Code(:class => "sn-mono text-primary text-xs", "PlutoUI.TableOfContents()"),
                    " sticks strictly within its own card bounds rather than escaping to the viewport edge."),
                Div(:class => "sn-card p-4 text-sm text-base-content/70 space-y-1.5 max-w-3xl",
                    P(Strong("Two simultaneous ToC levels: "),
                        "Use the outer ", Strong("On This Page"), " rail to jump across notebooks, and each notebook's internal ",
                        Strong("Table of Contents"), " to navigate headings strictly within that notebook. Drag sliders in any notebook — all three WasmGC runtimes stay independently live, and all three dispose cleanly on route change.")),
            ),
            For(notebooks) do (sec_id, slug, heading, subtitle)
                frag = _notebook_fragment(slug, base)
                Section(:id => sec_id, :class => "scroll-mt-24 space-y-4",
                    Div(:class => "flex items-baseline justify-between gap-4 flex-wrap border-b border-base-300 pb-3",
                        Div(:class => "space-y-1",
                            H2(:class => "sn-display text-2xl font-semibold text-base-content", heading),
                            P(:class => "text-sm text-base-content/65", subtitle)),
                        A(:href => "$(base)/notebooks/$(slug)/",
                            :class => "text-xs sn-mono text-primary hover:underline shrink-0",
                            "Open standalone view ->"),
                    ),
                    Div(:class => "sn-card px-5 sm:px-7 py-6 overflow-x-clip",
                        frag === nothing ?
                            P(:class => "text-base-content/50 text-sm", "Export missing for $(slug).") :
                            RawHtml(frag)),
                )
            end,
        ),
    )
end
