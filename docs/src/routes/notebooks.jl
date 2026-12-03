# /notebooks/: the featured-notebook gallery.
#
# Reads docs/notebooks-static/index.json at build time -> one card per notebook.
# Clicking a card navigates via Therapy's SPA router with View Transitions;
# Snapshot's data-therapy-rerun scripts hydrate each notebook cleanly on swap.

import JSON

() -> begin
    base = get(ENV, "SNAPDOCS_BASE", "")
    index_path = joinpath(@__DIR__, "..", "..", "notebooks-static", "index.json")
    entries = isfile(index_path) ? JSON.parsefile(index_path) : []

    badge(e) = begin
        status = get(e, "status", "failed")
        ci = get(e, "cells_interactive", 0); ct = get(e, "cells_total", 0)
        cf = get(e, "cells_fallback", 0); degraded = get(e, "degraded", 0)
        if status == "interactive"
            Span(:class => "badge badge-success badge-sm font-mono shrink-0",
                ct > 0 ? "$(ci)/$(ct) live$(cf > 0 ? " · $(cf) fb" : "")" : "live")
        elseif status == "static" && degraded > 0
            Span(:class => "badge badge-warning badge-sm font-mono shrink-0", "$(degraded) pending")
        elseif status == "static"
            Span(:class => "badge badge-ghost badge-sm font-mono shrink-0", "static")
        else
            Span(:class => "badge badge-error badge-sm font-mono shrink-0", "failed")
        end
    end

    tot_int = sum(e -> get(e, "cells_interactive", 0), entries; init=0)
    tot_cells = sum(e -> get(e, "cells_total", 0), entries; init=0)
    n_interactive_nb = count(e -> get(e, "status", "") == "interactive", entries)
    covers = ["sn-cover-a", "sn-cover-b", "sn-cover-c", "sn-cover-d"]

    Div(:class => "space-y-10",
        Div(:class => "space-y-4",
            H1(:class => "sn-display text-4xl sm:text-5xl font-semibold text-base-content", "Featured Notebooks"),
            P(:class => "text-base-content/65 max-w-3xl leading-relaxed",
                "Interactive ",
                A(:href => "https://plutojl.org", :target => "_blank", :rel => "noopener noreferrer", :class => "link link-primary", "Pluto.jl"),
                " notebooks compiled to WebAssembly islands and hosted inline as native Therapy components. ",
                "Drag sliders, inspect matrices, and switch between light and dark themes in the top bar without a Julia server."),
            tot_cells > 0 ?
                P(:class => "text-sm text-primary font-medium font-mono",
                    "$(tot_int)/$(tot_cells) interactive cells verified across $(n_interactive_nb) notebooks") : nothing,
            Div(:class => "sn-card px-4 py-3 text-sm text-base-content/70 max-w-3xl",
                Strong("Note: "),
                "Notebooks run real Julia code compiled by ",
                A(:href => "https://github.com/GroupTherapyOrg/WasmTarget.jl", :target => "_blank", :rel => "noopener noreferrer", :class => "link link-primary", "WasmTarget.jl"),
                " (including ", Code(:class => "sn-mono text-xs", "LinearAlgebra"), ", ",
                Code(:class => "sn-mono text-xs", "Statistics"), ", ",
                Code(:class => "sn-mono text-xs", "Random"), ", and ",
                A(:href => "https://github.com/GroupTherapyOrg/WasmMakie.jl", :target => "_blank", :rel => "noopener noreferrer", :class => "link link-primary", "WasmMakie"),
                " figures). Featured Pluto originals are lightly adapted where needed while preserving the full math and visuals."),
            Div(:class => "sn-card p-5 flex flex-col sm:flex-row sm:items-center justify-between gap-4 max-w-3xl",
                Div(:class => "space-y-1",
                    P(:class => "text-xs sn-mono uppercase tracking-wider text-primary", "Multi-Notebook Stress Test"),
                    P(:class => "text-sm text-base-content/75 leading-relaxed",
                        "See three live Pluto notebooks composed on a single Therapy page — each with its own scoped sticky ",
                        Code(:class => "sn-mono text-xs", "PlutoUI.TableOfContents()"),
                        " running alongside a page-level Therapy Table of Contents.")),
                A(:href => "$(base)/composition/", :class => "btn btn-primary btn-sm shrink-0", "Open Composition Demo ->"))
        ),
        isempty(entries) ?
            P(:class => "text-base-content/50 italic",
                "No exports found. Run `julia --project=. docs/export_notebooks.jl` to generate docs/notebooks-static/.") :
            Div(:class => "grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-5",
                For(entries) do e
                    status = get(e, "status", "failed")
                    href = "$(base)/notebooks/$(replace(e["slug"], " " => "%20"))/"
                    cover = covers[mod1(length(get(e, "slug", "x")), 4)]
                    kind_label = status == "interactive" ? "WasmGC Island" : "Static SSR"
                    card_inner = Div(:class => "sn-card sn-card-hover overflow-hidden flex flex-col h-full",
                        Div(:class => "sn-cover $(cover)",
                            Span(:class => "sn-kind sn-mono", kind_label)),
                        Div(:class => "p-5 flex flex-col gap-2.5 flex-1",
                            Div(:class => "flex items-start justify-between gap-2",
                                H3(:class => "sn-display text-lg font-semibold text-base-content leading-snug", e["title"]),
                                badge(e)),
                            P(:class => "text-sm text-base-content/65 leading-relaxed flex-1 line-clamp-3",
                                get(e, "description", "")),
                            status == "failed" ?
                                Pre(:class => "text-xs bg-error/10 text-error p-2 rounded-lg overflow-x-auto",
                                    Code(get(e, "error", "unknown error"))) :
                                Span(:class => "text-sm text-primary font-medium mt-auto", "Open notebook ->"))
                    )
                    status == "failed" ? card_inner :
                        A(:href => href, :class => "no-underline block h-full", card_inner)
                end
            )
    )
end
