const SNAPDOCS_BASE = get(ENV, "SNAPDOCS_BASE", "")
const REPO_URL = "https://github.com/GroupTherapyOrg/Snapshot.jl"

"""Snapshot.jl wordmark: stacked-card aperture mark + serif display with tri-color .jl suffix."""
function PIWordmark()
    A(:href => "$(SNAPDOCS_BASE)/", :class => "flex items-center gap-2.5 no-underline",
        RawHtml("""<svg width="26" height="26" viewBox="0 0 100 100" aria-hidden="true" class="shrink-0"><g transform="translate(-3 0)"><rect x="18" y="15" width="50" height="50" rx="9" fill="var(--color-base-100)" stroke="currentColor" stroke-width="5"/><rect x="28" y="25" width="50" height="50" rx="9" fill="var(--color-base-100)" stroke="currentColor" stroke-width="5"/><rect x="38" y="35" width="50" height="50" rx="9" fill="var(--color-primary)" stroke="currentColor" stroke-width="5"/><circle cx="63" cy="60" r="9" fill="var(--color-base-100)"/></g></svg>"""),
        RawHtml("""<span class="sn-display text-xl font-semibold text-base-content">Snapshot<span class="text-primary">.</span><span class="text-secondary">j</span><span class="text-accent">l</span></span>"""),
    )
end

function Layout(content)
    base = SNAPDOCS_BASE
    Fragment(
        RawHtml("""<link rel="icon" type="image/svg+xml" href="$(base)/assets/favicon.svg">
<link rel="icon" type="image/png" sizes="32x32" href="$(base)/assets/favicon-32x32.png">
<link rel="icon" type="image/png" sizes="16x16" href="$(base)/assets/favicon-16x16.png">
<link rel="apple-touch-icon" href="$(base)/assets/apple-touch-icon.png">"""),
        # npm-built Tailwind stylesheet (Therapy tailwind=false), served via the
        # assets/ staticfiles route (base-path aware, works dev + GH Pages build).
        RawHtml("""<link rel="stylesheet" href="$(base)/assets/styles.css">"""),
        # Snapshot fragments remain scoped components; document-global resources
        # belong in the host and are loaded once rather than once per notebook.
        RawHtml("""<link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/katex@0.11.1/dist/katex.min.css">
<script defer src="https://cdn.jsdelivr.net/npm/katex@0.11.1/dist/katex.min.js"></script>"""),
        # Theme init (before paint): normalize strictly to fun-light / fun-dark.
        RawHtml("""<script>(function(){try{function norm(v){if(!v)return null;if(v==='fun-dark'||v==='dark'||v==='classic-dark')return 'fun-dark';if(v==='fun-light'||v==='light'||v==='classic-light')return 'fun-light';return null;}var u=norm(new URLSearchParams(location.search).get('theme'));var s=norm(localStorage.getItem('snap-theme'));var dk=window.matchMedia&&window.matchMedia('(prefers-color-scheme: dark)').matches;var t=u||s||(dk?'fun-dark':'fun-light');document.documentElement.setAttribute('data-theme',t);if(u||localStorage.getItem('snap-theme')!==t){try{if(u)localStorage.setItem('snap-theme',t);else if(localStorage.getItem('snap-theme')&&!s)localStorage.removeItem('snap-theme');}catch(e){}}if(window.matchMedia){var mq=window.matchMedia('(prefers-color-scheme: dark)');var f=function(e){if(!norm(localStorage.getItem('snap-theme'))){var nt=e.matches?'fun-dark':'fun-light';document.documentElement.setAttribute('data-theme',nt);document.querySelectorAll('.snap-notebook').forEach(function(n){n.setAttribute('data-theme',nt)});}};if(mq.addEventListener)mq.addEventListener('change',f);}}catch(e){}})();</script>"""),
        RawHtml("""<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link href="https://fonts.googleapis.com/css2?family=Fraunces:ital,opsz,wght@0,9..144,400..700;1,9..144,400..600&family=Inter:wght@400;500;600;700&family=JetBrains+Mono:wght@400;500&display=swap" rel="stylesheet">"""),
        Div(:class => "min-h-screen flex flex-col overflow-x-clip",
            Header(:class => "sn-topbar sticky top-0 z-30",
                Div(:class => "w-full max-w-7xl mx-auto px-5 sm:px-8 h-16 flex items-center justify-between gap-4",
                    PIWordmark(),
                    Nav(:class => "flex items-center gap-2 sm:gap-4",
                        Div(:class => "flex items-center gap-1 sm:gap-2",
                            A(:href => "$(base)/how-it-works/", :class => "px-2.5 py-1.5 rounded-lg text-sm font-medium text-base-content/70 hover:text-base-content hover:bg-base-300/50 transition-colors no-underline hidden sm:inline-flex", "How it works"),
                            A(:href => "$(base)/notebooks/", :class => "px-2.5 py-1.5 rounded-lg text-sm font-medium text-base-content/70 hover:text-base-content hover:bg-base-300/50 transition-colors no-underline inline-flex", "Notebooks"),
                            A(:href => "$(base)/composition/", :class => "px-2.5 py-1.5 rounded-lg text-sm font-medium text-base-content/70 hover:text-base-content hover:bg-base-300/50 transition-colors no-underline hidden md:inline-flex", "Composition"),
                        ),
                        Span(:class => "hidden md:block h-4 w-px bg-base-300", :aria_hidden => "true"),
                        Div(:class => "flex items-center gap-2",
                            A(:href => "https://grouptherapyorg.github.io/Therapy.jl/", :target => "_blank", :rel => "noopener noreferrer",
                                :class => "sn-ext-pill hidden md:inline-flex no-underline",
                                Span("Therapy.jl"),
                                RawHtml("""<svg class="w-3.5 h-3.5 opacity-70" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M7 17 17 7"/><path d="M7 7h10v10"/></svg>"""),
                            ),
                            A(:href => REPO_URL, :target => "_blank", :rel => "noopener noreferrer", :aria_label => "Snapshot.jl on GitHub",
                                :class => "inline-flex items-center justify-center w-8 h-8 rounded-lg text-base-content/60 hover:text-base-content hover:bg-base-300/60 transition-colors",
                                RawHtml("""<svg class="w-[18px] h-[18px]" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true"><path d="M12 0c-6.626 0-12 5.373-12 12 0 5.302 3.438 9.8 8.207 11.387.599.111.793-.261.793-.577v-2.234c-3.338.726-4.033-1.416-4.033-1.416-.546-1.387-1.333-1.756-1.333-1.756-1.089-.745.083-.729.083-.729 1.205.084 1.839 1.237 1.839 1.237 1.07 1.834 2.807 1.304 3.492.997.107-.775.418-1.305.762-1.604-2.665-.305-5.467-1.334-5.467-5.931 0-1.311.469-2.381 1.236-3.221-.124-.303-.535-1.524.117-3.176 0 0 1.008-.322 3.301 1.23.957-.266 1.983-.399 3.003-.404 1.02.005 2.047.138 3.006.404 2.291-1.552 3.297-1.23 3.297-1.23.653 1.653.242 2.874.118 3.176.77.84 1.235 1.911 1.235 3.221 0 4.609-2.807 5.624-5.479 5.921.43.372.823 1.102.823 2.222v3.293c0 .319.192.694.801.576 4.765-1.589 8.199-6.086 8.199-11.386 0-6.627-5.373-12-12-12z"/></svg>"""),
                            ),
                            DarkModeToggle(),
                        ),
                    ),
                ),
            ),
            MainEl(:id => "page-content", :class => "flex-1 w-full max-w-7xl mx-auto px-5 sm:px-8 py-10 sm:py-14",
                content
            ),
            Footer(:class => "w-full max-w-7xl mx-auto px-5 sm:px-8 py-10 border-t border-base-300/70 text-center space-y-2",
                P(:class => "text-sm text-base-content/60",
                    "Pluto notebooks compiled to WebAssembly islands and hosted as native Therapy components, with no Julia server."),
            ),
        ),
        # Toggle fun-light <-> fun-dark on <html> + every inline .snap-notebook,
        # and sync newly swapped notebooks after Therapy SPA loads.
        RawHtml("""<script>(function(){if(window.__piThemeWired)return;window.__piThemeWired=1;function syncTheme(t){document.querySelectorAll('.snap-notebook').forEach(function(n){n.setAttribute('data-theme',t)});}document.addEventListener('click',function(e){var b=e.target.closest('[data-sn-theme-toggle]');if(!b)return;var cur=document.documentElement.getAttribute('data-theme');var next=(cur==='fun-dark')?'fun-light':'fun-dark';document.documentElement.setAttribute('data-theme',next);try{localStorage.setItem('snap-theme',next)}catch(e){}syncTheme(next);});window.addEventListener('therapy:router:loaded',function(){var t=document.documentElement.getAttribute('data-theme')||'fun-light';syncTheme(t);});syncTheme(document.documentElement.getAttribute('data-theme')||'fun-light');document.addEventListener('click',function(e){var btn=e.target.closest('[data-sn-copy]');if(!btn)return;var wrap=btn.parentElement;var code=wrap&&wrap.querySelector('pre code');if(!code)return;var txt=code.textContent||'';if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(txt).then(function(){btn.setAttribute('data-copied','');setTimeout(function(){btn.removeAttribute('data-copied');},1600);}).catch(function(){});}});})();</script>"""),
    )
end
