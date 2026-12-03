# Clean fun-light / fun-dark theme toggle button.
# Click handling is delegated in Layout.jl so it stays wired across Therapy View Transitions;
# icon visibility is driven purely by :root[data-theme="fun-dark"] in input.css.

function DarkModeToggle()
    Button(
        :type => "button",
        Symbol("data-sn-theme-toggle") => "true",
        :aria_label => "Toggle light and dark theme",
        :title => "Switch light / dark theme",
        :class => "inline-flex items-center justify-center w-8 h-8 rounded-lg text-base-content/65 hover:text-base-content hover:bg-base-300/60 transition-colors",
        RawHtml("""<svg class="sn-icon-moon w-[18px] h-[18px]" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg><svg class="sn-icon-sun w-[18px] h-[18px]" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2"/><path d="M12 20v2"/><path d="m4.93 4.93 1.41 1.41"/><path d="m17.66 17.66 1.41 1.41"/><path d="M2 12h2"/><path d="M20 12h2"/><path d="m6.34 17.66-1.41 1.41"/><path d="m19.07 4.93-1.41 1.41"/></svg>"""),
    )
end
