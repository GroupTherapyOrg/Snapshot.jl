# CodeBlock.jl — SSR Julia syntax-highlighted code blocks with copy button.
#
# Uses Julia's stdlib JuliaSyntaxHighlighting semantic face annotations (no inline
# hardcoded light-mode colors, zero client-side highlighter JS, zero FOUC across
# Therapy View Transitions). Styled with high-contrast jewel-bright `.sn-tok-*`
# tokens matching GroupTherapyOrg's shared docs palette.

const _SN_FACE_CLASS = Dict{Symbol, String}(
    :julia_keyword => "sn-tok-keyword",
    :julia_comment => "sn-tok-comment",
    :julia_funcall => "sn-tok-fn",
    :julia_broadcast => "sn-tok-op",
    :julia_string => "sn-tok-string",
    :julia_string_delim => "sn-tok-string",
    :julia_cmdstring => "sn-tok-string",
    :julia_char => "sn-tok-string",
    :julia_char_delim => "sn-tok-string",
    :julia_number => "sn-tok-number",
    :julia_bool => "sn-tok-bool",
    :julia_symbol => "sn-tok-symbol",
    :julia_macro => "sn-tok-macro",
    :julia_type => "sn-tok-type",
    :julia_typedec => "sn-tok-op",
    :julia_assignment => "sn-tok-op",
    :julia_operator => "sn-tok-op",
    :julia_comparison => "sn-tok-op",
    :julia_punctuation => "sn-tok-punct",
    :julia_rainbow_paren_1 => "sn-tok-punct",
    :julia_rainbow_paren_2 => "sn-tok-punct",
    :julia_rainbow_paren_3 => "sn-tok-punct",
    :julia_rainbow_bracket_1 => "sn-tok-punct",
    :julia_rainbow_bracket_2 => "sn-tok-punct",
    :julia_rainbow_curly_1 => "sn-tok-punct",
)

function _sn_escape_html(s::AbstractString)
    s = replace(s, "&" => "&amp;")
    s = replace(s, "<" => "&lt;")
    s = replace(s, ">" => "&gt;")
    return s
end

function _highlight_julia_html(code::AbstractString)
    ann = Main.JuliaSyntaxHighlighting.highlight(String(code))
    io = IOBuffer()
    for (substr, anns) in Base.eachregion(ann)
        cls = ""
        for a in anns
            if a.label === :face && a.value isa Symbol
                c = get(_SN_FACE_CLASS, a.value, "")
                if !isempty(c)
                    cls = c
                    break
                end
            end
        end
        escaped = _sn_escape_html(String(substr))
        if isempty(cls)
            print(io, escaped)
        else
            print(io, "<span class=\"", cls, "\">", escaped, "</span>")
        end
    end
    return String(take!(io))
end

const _SN_COPY_BUTTON_HTML = """<button type="button" data-sn-copy class="sn-copy-btn" aria-label="Copy code"><span class="sn-copy-idle">Copy</span><span class="sn-copy-done">Copied</span></button>"""

function CodeBlock(code::AbstractString; compact::Bool=false, copy::Bool=true)
    highlighted = _highlight_julia_html(code)
    pre_cls = compact ?
        "sn-code-block p-3.5 text-xs leading-relaxed" :
        "sn-code-block p-5 pr-16 text-sm leading-relaxed"
    Div(:class => "relative group min-w-0",
        copy ? RawHtml(_SN_COPY_BUTTON_HTML) : nothing,
        Pre(:class => pre_cls, Code(:class => "sn-mono", RawHtml(highlighted))),
    )
end
