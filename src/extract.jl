# islands/extract.jl — M1: bond-group → compilable Julia function extraction
#
# For each bond-connection group, find the cells that depend on its bonds and
# turn EACH dependent cell into a self-contained Julia function
#
#     cellbody_<id>(bond₁::T₁, bond₂::T₂, …) :: String
#
# that recomputes the cell's OUTPUT BODY string from bond values alone:
#   - bond variables become typed parameters (types observed from the live
#     workspace, where the notebook has already run with initial bond values);
#   - the transitive upstream cell code the target needs is inlined, in
#     topological order (struct/import/using/const cells are hoisted into a
#     module-level `preamble` instead — they can't live in a function body);
#   - recursion stops at @bind cells: bonds are parameters, not code;
#   - the body string is produced per the cell's original mime:
#       text/plain          → string(value)
#       text/html (md"…")   → sentinel-spliced static skeleton + string(slots)
#
# Extraction is *judged*: anything outside the supported shape marks the cell
# plan (and its group) not-ok with a reason. Compilation (M2) and the
# differential oracle (M4) judge further. Nothing silently degrades.

import Pluto
import Pluto: Notebook, Cell, ServerSession
import PlutoDependencyExplorer
import UUIDs: UUID
import Dates
import Markdown
import InteractiveUtils


# ─────────────────────────────────────────────────────────────────────────────
# Result types
# ─────────────────────────────────────────────────────────────────────────────

Base.@kwdef struct CellPlan
    cell_id::UUID
    mime::String
    export_name::String
    fn_expr::Union{Expr,Nothing}     # function (bonds…) … end — nothing if !ok
    ok::Bool
    reasons::Vector{String} = String[]
    # :string — fn returns the body string; :tree — fn returns the raw value,
    # rendered into Pluto's tree+object body via the bridge read-side walker
    body_kind::Symbol = :string
end

Base.@kwdef struct ExtractedGroup
    bond_names::Vector{Symbol}             # sorted
    arg_types::Vector{DataType}            # observed from workspace, same order
    initial_values::Vector{Any}            # current (=initial) workspace values
    preamble::Vector{Expr}                 # struct/import/using/const cell exprs
    cell_plans::Vector{CellPlan}           # one per dependent cell, topo order
    ok::Bool
    reasons::Vector{String} = String[]
    # true when some workspace value was `missing` (headless run of a widget
    # without initial_value) and we synthesized initials from
    # possible_bond_values. Original bodies are then missing-tainted and NOT
    # reproducible — skip initial-body verification, trust the oracle.
    synthetic_initials::Bool = false
    # per-bond sampling domains for the oracle; `nothing` = use
    # possible_bond_values. Populated by HTML-widget introspection.
    domains::Vector{Any} = Any[]
    # per-bond transform tables (raw widget value ⇒ transform_value output)
    # for finite-domain widgets whose transform is not the identity —
    # `nothing` = identity. The shim looks raw values up before marshalling.
    transforms::Vector{Any} = Any[]
end

is_ok(g::ExtractedGroup) = g.ok && all(p -> p.ok, g.cell_plans)

# ─────────────────────────────────────────────────────────────────────────────
# Cell classification helpers
# ─────────────────────────────────────────────────────────────────────────────

_is_bind_macro_head(m) =
    (m isa Symbol && (m === Symbol("@bind") || m === Symbol("@bindname"))) ||
    (m isa Expr && m.head === :. && length(m.args) == 2 &&
     (m.args[2] == QuoteNode(Symbol("@bind")) || m.args[2] == QuoteNode(Symbol("@bindname"))))

"Does `ex` contain a `@bind` / `@bindname` macrocall (either directly in AST or inside a `\$(...)` interpolation of a string macro like `md\"...\"` / `htl\"...\"`)?"
function _has_bind_macrocall(ex)::Bool
    ex isa Expr || return false
    if ex.head === :macrocall && !isempty(ex.args)
        _is_bind_macro_head(ex.args[1]) && return true
        for a in ex.args[2:end]
            if a isa String && occursin("@bind", a)
                for inner in _extract_dollar_interpolations(a)
                    iex = Meta.parse(inner; raise=false)
                    _has_bind_macrocall(iex) && return true
                end
            end
        end
    end
    return any(_has_bind_macrocall, ex.args)
end

function _find_matching_paren(s::AbstractString, open_idx::Int)::Union{Int,Nothing}
    n = lastindex(s)
    (open_idx <= n && s[open_idx] == '(') || return nothing
    depth = 0
    k = open_idx
    prev = '\0'
    while k <= n
        c = s[k]
        if c == '#'
            nk = k < n ? nextind(s, k) : n + 1
            if nk <= n && s[nk] == '='
                # block comment #= ... =#
                bdepth = 1
                k = nk < n ? nextind(s, nk) : n + 1
                while k <= n && bdepth > 0
                    c1 = s[k]
                    nk2 = k < n ? nextind(s, k) : n + 1
                    if c1 == '#' && nk2 <= n && s[nk2] == '='
                        bdepth += 1
                        k = nk2 < n ? nextind(s, nk2) : n + 1
                    elseif c1 == '=' && nk2 <= n && s[nk2] == '#'
                        bdepth -= 1
                        k = nk2 < n ? nextind(s, nk2) : n + 1
                    else
                        k = nk2
                    end
                end
                prev = '#'
                continue
            else
                # line comment # ... \n
                while k <= n && s[k] != '\n'
                    k = k < n ? nextind(s, k) : n + 1
                end
                prev = '\n'
                k <= n && (k = k < n ? nextind(s, k) : n + 1)
                continue
            end
        elseif c == '"'
            n1 = k < n ? nextind(s, k) : n + 1
            n2 = n1 <= n ? nextind(s, n1) : n + 1
            triple = (n1 <= n && s[n1] == '"' && n2 <= n && s[n2] == '"')
            if triple
                k = n2 < n ? nextind(s, n2) : n + 1
                while k <= n
                    sc = s[k]
                    if sc == '\\' && k < n
                        k = nextind(s, k)
                        k = k < n ? nextind(s, k) : n + 1
                    elseif sc == '$' && k < n && s[nextind(s, k)] == '('
                        sub_end = _find_matching_paren(s, nextind(s, k))
                        k = sub_end === nothing ? (nextind(s, k) < n ? nextind(s, nextind(s, k)) : n + 1) :
                            (sub_end < n ? nextind(s, sub_end) : n + 1)
                    elseif sc == '"'
                        t1 = k < n ? nextind(s, k) : n + 1
                        t2 = t1 <= n ? nextind(s, t1) : n + 1
                        if t1 <= n && s[t1] == '"' && t2 <= n && s[t2] == '"'
                            k = t2 < n ? nextind(s, t2) : n + 1
                            break
                        end
                        k = t1
                    else
                        k = k < n ? nextind(s, k) : n + 1
                    end
                end
            else
                k = n1
                while k <= n
                    sc = s[k]
                    if sc == '\\' && k < n
                        k = nextind(s, k)
                        k = k < n ? nextind(s, k) : n + 1
                    elseif sc == '$' && k < n && s[nextind(s, k)] == '('
                        sub_end = _find_matching_paren(s, nextind(s, k))
                        k = sub_end === nothing ? (nextind(s, k) < n ? nextind(s, nextind(s, k)) : n + 1) :
                            (sub_end < n ? nextind(s, sub_end) : n + 1)
                    elseif sc == '"'
                        k = k < n ? nextind(s, k) : n + 1
                        break
                    else
                        k = k < n ? nextind(s, k) : n + 1
                    end
                end
            end
            prev = '"'
            continue
        elseif c == '\'' && !(isletter(prev) || isdigit(prev) || prev in ('_', '\'', ')', ']', '}'))
            k = k < n ? nextind(s, k) : n + 1
            if k <= n && s[k] == '\\' && k < n
                k = nextind(s, k)
            end
            while k <= n && s[k] != '\'' && s[k] != '\n'
                k = k < n ? nextind(s, k) : n + 1
            end
            k <= n && s[k] == '\'' && (k = k < n ? nextind(s, k) : n + 1)
            prev = '\''
            continue
        end
        c == '(' && (depth += 1)
        c == ')' && (depth -= 1)
        depth == 0 && return k
        prev = c
        k = k < n ? nextind(s, k) : n + 1
    end
    return nothing
end

function _extract_dollar_interpolations(s::AbstractString)::Vector{String}
    out = String[]
    i = firstindex(s)
    n = lastindex(s)
    while i <= n
        c = s[i]
        if c == '\\' && i < n
            ni = nextind(s, i)
            i = ni < n ? nextind(s, ni) : n + 1
            continue
        elseif c == '$' && i < n
            j = nextind(s, i)
            if s[j] == '('
                k = _find_matching_paren(s, j)
                if k !== nothing && k > j
                    push!(out, String(s[nextind(s, j):prevind(s, k)]))
                    i = k < n ? nextind(s, k) : n + 1
                    continue
                end
            end
        end
        i = i < n ? nextind(s, i) : n + 1
    end
    return out
end

"Does this cell's code contain a real `@bind` / `@bindname` macrocall?"
function is_bind_cell(cell::Cell)::Bool
    occursin("@bind", cell.code) || return false
    ex = _parse_cell(cell)
    ex === nothing ? true : _has_bind_macrocall(ex)
end

"Extract the widget expression `<el>` from `@bind <target> <el>` / `@bindname <target> <el>` in `ex`."
function _find_bind_widget_expr(ex, target::Symbol)
    ex isa Expr || return nothing
    if ex.head === :macrocall && length(ex.args) >= 4
        if _is_bind_macro_head(ex.args[1])
            if ex.args[3] === target
                return ex.args[4]
            end
        end
        for a in ex.args[2:end]
            if a isa String && occursin("@bind", a)
                for inner in _extract_dollar_interpolations(a)
                    iex = Meta.parse(inner; raise=false)
                    hit = _find_bind_widget_expr(iex, target)
                    hit !== nothing && return hit
                end
            end
        end
    end
    for a in ex.args
        hit = _find_bind_widget_expr(a, target)
        hit !== nothing && return hit
    end
    return nothing
end

"Top-level expr kinds that must live at module level, not in a function body."
function _is_preamble_expr(ex)
    ex isa Expr || return false
    ex.head in (:struct, :abstract, :primitive, :import, :using, :module, :macro) && return true
    ex.head === :macrocall && return false
    if ex.head === :const
        return true
    end
    false
end

"Is this a NAMED top-level function/method definition — `function f(…) … end`,
short-form `f(x) = …`, or with a `where`? (Anonymous `(x)->…` and plain
assignments `x = …` are NOT.) Such definitions belong at top level: inlined
into a recompute-function body Julia lowers them to a gensym local closure
(`#NNNN#f`) that shadows the global (constructors self-recurse / `UndefVar`).
They are hoisted to the preamble UNLESS they close over a bond (see
`_split_preamble`)."
function _is_funcdef_expr(ex)
    ex isa Expr || return false
    ex.head === :function && return true
    if ex.head === :(=)
        lhs = ex.args[1]
        while lhs isa Expr && lhs.head in (:where, :(::))
            lhs = lhs.args[1]
        end
        return lhs isa Expr && lhs.head === :call
    end
    false
end

"A docstring'd definition — `\"…\" function f … end` or `@doc \"…\" f(x)=…` — parses
as a `@doc` macrocall wrapping the funcdef. Unwrap it to the bare def so it hoists to
the preamble like any funcdef; otherwise it falls to the body path, where `@doc`
expansion in local scope drops the def's RETURN (silently wrong island output). The
docstring is irrelevant to compilation, so it is discarded."
function _unwrap_docstring(ex)
    (ex isa Expr && ex.head === :macrocall && length(ex.args) >= 2) || return ex
    m = ex.args[1]
    isdoc = (m === Symbol("@doc")) ||
            (m isa GlobalRef && m.name === Symbol("@doc")) ||
            (m isa Expr && m.head === :. && length(m.args) == 2 &&
             m.args[2] isa QuoteNode && m.args[2].value === Symbol("@doc"))
    isdoc || return ex
    inner = ex.args[end]
    _is_funcdef_expr(inner) ? inner : ex
end

"Does `ex` reference any symbol in `names` (recursive)? Used to keep
bond-closing definitions in the body, where the bond is a parameter."
function _refs_any(ex, names::Set{Symbol})
    isempty(names) && return false
    ex isa Symbol && return ex in names
    ex isa Expr || return false
    for a in ex.args
        _refs_any(a, names) && return true
    end
    false
end

"Parameter names a function-def signature binds (they SHADOW outer names, so a
def with `f(n) = …` does NOT close over a bond named `n`)."
function _funcdef_params(def::Expr)
    sig = def.args[1]
    while sig isa Expr && sig.head in (:where, :(::))
        sig = sig.args[1]
    end
    params = Symbol[]
    sig isa Expr && sig.head === :call || return params
    for a in sig.args[2:end]
        _collect_param_names!(params, a)
    end
    params
end
function _collect_param_names!(acc, a)
    if a isa Symbol
        push!(acc, a)
    elseif a isa Expr
        if a.head === :(::)
            a.args[1] isa Symbol && push!(acc, a.args[1])
        elseif a.head in (:kw, :(...))
            _collect_param_names!(acc, a.args[1])
        elseif a.head === :parameters
            for p in a.args; _collect_param_names!(acc, p); end
        end
    end
end

"A named def hoists unless it references a bond it does NOT itself shadow as a
parameter (a `f(n)=…` with bond `n` is fine to hoist — `n` is the param)."
_funcdef_hoistable(def::Expr, bonds::Set{Symbol}) =
    !_refs_any(def, setdiff(bonds, Set(_funcdef_params(def))))

"Rewrite a type-annotated top-level assignment `x::T = v` → `x = convert(T, v)`.
Top-level `x::T = v` is legal global-binding syntax in Pluto, but once inlined
into a recompute-function body `x` is a local: the annotation is then either
illegal (the name is used outside the block — \"type of `x` declared in inner
scope\") or collides with another cell's/branch's decl (\"multiple type
declarations for `x`\"). `x::T = v` binds `x` to `convert(T, v)` — so the
`convert` form preserves the value AND its type (e.g. `n::Int64 = 100.0` stays
`Int64(100)`, not `Float64`) without a local type declaration. Leaves
everything else untouched."
function _strip_toplevel_type_annot(ex)
    ex isa Expr || return ex
    if ex.head === :(=) && ex.args[1] isa Expr &&
       ex.args[1].head === :(::) && ex.args[1].args[1] isa Symbol
        name, T, v = ex.args[1].args[1], ex.args[1].args[2], ex.args[2]
        return Expr(:(=), name, Expr(:call, :convert, T, v))
    end
    # Recurse into SAME-SCOPE control flow so branch-local `x::T = v` (e.g. a
    # value set with the same type across `if`/`elseif` arms) is caught too —
    # once inlined those arms share the recompute fn's scope and collide. Do
    # NOT descend into new scopes (`let`/`for`/`while`/`function`/`->`): a typed
    # local there is genuinely isolated and legal.
    if ex.head in (:if, :elseif, :block, :begin, :&&, :||, :try)
        return Expr(ex.head, map(_strip_toplevel_type_annot, ex.args)...)
    end
    ex
end

# ─────────────────────────────────────────────────────────────────────────────
# Export-time partial evaluation of bond-INDEPENDENT upstream
#
# The recompute fn inlines the upstream closure as CODE. But an upstream cell
# that does NOT depend on the group's bonds produces the SAME value for every
# bond setting — so its producer code is dead weight that still has to compile.
# When that producer pulls heavy library machinery (objectid/Method/show via
# symbolic diff, image loads, Dicts), inlining it sinks the whole group. If the
# produced VALUE is a simple constant, we evaluate it once in the workspace and
# bake the literal instead — the producer code is never compiled. Non-bakeable
# values (functions, matrices, structs, huge arrays) fall back to inlining, so
# this is strictly an optimization: it can only remove a compile burden, never
# add one.
# ─────────────────────────────────────────────────────────────────────────────

"Can `v` be baked into the recompute fn as a literal constant? Conservative:
scalars / strings / (named)tuples of those. Excludes functions, matrices,
structs, and VECTORS — a baked vector constant adds an array type to the module
and surfaces a WasmTarget `compile_multi` type-index collision (array vs bridge
accessor func types — gap recorded; conv1d/Collatz). Re-allow vectors once that
WT bug is fixed."
function _bakeable_const(v)
    v isa Union{Bool,Int8,Int16,Int32,Int64,UInt8,UInt16,UInt32,UInt64,
                Float16,Float32,Float64,Char} && return true
    v isa AbstractString && return true
    v isa Tuple && return all(_bakeable_const, v)
    v isa NamedTuple && return all(_bakeable_const, values(v))
    false
end

"If every global this bond-independent upstream cell defines is a bakeable
constant, return `[var = <literal>, …]` (the producer code is then dropped);
otherwise `nothing` → inline the producer as before. Bails on functions so a
body-defined closure is never lost."
function _try_bake_cell(session::ServerSession, notebook::Notebook, up::Cell, topology)
    defs = collect(topology.nodes[up].definitions)
    isempty(defs) && return nothing
    baked = Any[]
    for v in defs
        val = try
            Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook), v)
        catch
            return nothing
        end
        (val isa Function || val isa Type) && return nothing
        _bakeable_const(val) || return nothing
        push!(baked, Expr(:(=), v, QuoteNode(val)))
    end
    baked
end

# ─────────────────────────────────────────────────────────────────────────────
# Baked finite-domain transforms
#
# A finite-domain widget (Select/Slider of options) sends a small client KEY;
# `transform_bond_value` maps that key to the value the notebook sees. When that
# transformed value is OUTSIDE the bridge universe (e.g. a `Function` chosen
# from `Slider([sin, cos, sqrt])`), we cannot marshal it into wasm. But the key
# IS marshallable — so type the wasm arg by the key and BAKE the key⇒value
# lookup into the recompute fn as a conditional. WasmTarget compiles a
# function-typed local selected by a branch (spike: `k==1 ? sin : cos` then
# `fn(x)` validates), so this turns function-valued bonds into real islands.
# ─────────────────────────────────────────────────────────────────────────────

"Can this transformed value be baked into the fn body as a literal selection?
Functions are the target case (they reference cleanly and WasmTarget calls
them); large/heap values (Matrices) are intentionally excluded — embedding them
as constants is heavy and trips WasmTarget's color-type codegen."
_bakeable(tv) = tv isa Function

"Build `keyarg == k₁ ? v₁ : keyarg == k₂ ? v₂ : … : vₙ` from a raw⇒transformed
table, with the transformed VALUES (functions) spliced in as objects and the
raw keys as literals."
function _bake_select_expr(keyarg::Symbol, table)
    expr = table[end][2]                                   # default: last value
    for i in (length(table) - 1):-1:1
        rk, tv = table[i]
        expr = Expr(:if, Expr(:call, :(==), keyarg, rk), tv, expr)
    end
    expr
end

"Top-level `Pkg.<setup>(…)` calls (the nbpkg-disabling escape hatch for
unregistered packages, e.g. `Pkg.activate(...)`) — environment setup is the
HOST's concern (`compile_group(env_dir=…)` activates the notebook env around
eval/compile), so these are DROPPED from extraction: inlined into a
recompute fn they would probe-fail every dependent cell."
function _is_pkg_setup_expr(ex)
    ex isa Expr && ex.head === :call || return false
    f = ex.args[1]
    f isa Expr && f.head === :. && length(f.args) == 2 || return false
    f.args[1] === :Pkg && f.args[2] isa QuoteNode &&
        f.args[2].value in (:activate, :instantiate, :resolve, :add, :develop, :status)
end

"Split a cell's parsed expr into `(preamble_exprs, body_exprs, body_lines)`.
`:toplevel` wrappers (e.g. from a trailing `;` in the cell) flatten like
`:block`s. `body_lines[i]` holds the closest preceding `LineNumberNode` (or
`nothing`) for `body_exprs[i]` so cell-body stack frames keep their exact
Pluto `#==#<uuid>:line` source location."
function _split_preamble_with_lines(
    ex,
    bond_names::Set{Symbol}=Set{Symbol}(),
    current_line::Union{Nothing,LineNumberNode}=nothing,
)
    pre, body = Expr[], Any[]
    body_lines = Union{Nothing,LineNumberNode}[]
    exprs = (ex isa Expr && ex.head in (:block, :toplevel)) ? ex.args : [ex]
    lnn = current_line
    for sub in exprs
        sub === nothing && continue
        if sub isa LineNumberNode
            lnn = sub
            continue
        end
        sub = _unwrap_docstring(sub)   # `@doc "…" function f…` -> bare funcdef (hoistable)
        if sub isa Expr && sub.head in (:block, :toplevel)
            spre, sbody, slines = _split_preamble_with_lines(sub, bond_names, lnn)
            append!(pre, spre)
            append!(body, sbody)
            append!(body_lines, slines)
            if !isempty(slines) && slines[end] !== nothing
                lnn = slines[end]
            end
        elseif _is_pkg_setup_expr(sub)
            continue
        elseif _is_preamble_expr(sub)
            push!(pre, sub)
        elseif _is_funcdef_expr(sub) && _funcdef_hoistable(sub, bond_names)
            # named def that does NOT close over a bond -> hoist to top level
            push!(pre, sub)
        else
            push!(body, _strip_toplevel_type_annot(sub))
            push!(body_lines, lnn)
        end
    end
    (pre, body, body_lines)
end

"Split a cell's parsed expr into (preamble_exprs, body_exprs)."
function _split_preamble(ex, bond_names::Set{Symbol}=Set{Symbol}())
    pre, body, _ = _split_preamble_with_lines(ex, bond_names)
    (pre, body)
end

_has_parse_error(ex) = ex isa Expr &&
    (ex.head in (:error, :incomplete) || any(_has_parse_error, ex.args))

function _cell_filename(cell::Cell; notebook_path::AbstractString="")::String
    base = isempty(notebook_path) ? "cell" : basename(String(notebook_path))
    return "$(base)#==#$(cell.cell_id)"
end

function _parse_cell(cell::Cell; notebook_path::AbstractString="")
    # Pluto cells are complete source units, not necessarily one expression.
    # `Meta.parse` silently stops after the first expression and reports an
    # otherwise harmless trailing comment/newline as an extra token. Passing
    # Pluto's `<file>#==#<uuid>` filename preserves exact cell UUIDs and line
    # numbers through sandbox evaluation and WasmTarget/TrimVerifier stacktraces.
    ex = Meta.parseall(cell.code; filename=_cell_filename(cell; notebook_path))
    _has_parse_error(ex) ? nothing : ex
end

_import_leaf(x) = x isa Symbol ? x :
    x isa QuoteNode && x.value isa Symbol ? x.value :
    x isa Expr && x.head === :. && !isempty(x.args) ? _import_leaf(last(x.args)) :
    x isa Expr && x.head === :as && length(x.args) == 2 ? _import_leaf(x.args[2]) : nothing

"The module path in one using/import spec, without selectors or an alias."
function _import_module_spec(spec)
    spec isa Expr && spec.head === :(:) && return first(spec.args)
    spec isa Expr && spec.head === :as && return first(spec.args)
    spec
end

"Turn a parsed module path into an expression resolvable inside the notebook
workspace. Julia parses `.Local` as `Expr(:., :., :Local)`; once the using-cell
has run, the notebook module owns an ordinary `Local` binding."
function _workspace_module_expr(spec)
    modspec = _import_module_spec(spec)
    if modspec isa Expr && modspec.head === :.
        parts = Any[p isa QuoteNode ? p.value : p for p in modspec.args]
        while !isempty(parts) && first(parts) === :.
            popfirst!(parts)
        end
        isempty(parts) && return nothing
        # A one-component path parses as Expr(:., :Foo), which Core.eval reads
        # as the dot/broadcast operator. Resolve it as the ordinary Foo binding.
        return length(parts) == 1 ? first(parts) : Expr(:., parts...)
    end
    modspec
end

"Names made available by an import expression. Explicit names are determined
syntactically. For plain `using Foo`, exported names are read from the already
running Pluto workspace: this neither loads Foo in Snapshot's process nor
assumes that Pluto and the compiler share a module table."
function _import_names(session, notebook, ex; analysis_status=nothing,
                       direct_names=nothing, module_names=nothing)::Set{Symbol}
    names_out = Set{Symbol}()
    ex isa Expr && ex.head in (:using, :import) || return names_out
    for spec in ex.args
        # `using Foo: x, y` parses as `Expr(:(:), Foo, x, y)`.
        if spec isa Expr && spec.head === :(:)
            for name in spec.args[2:end]
                exposed = _import_leaf(name)
                if exposed !== nothing
                    push!(names_out, exposed)
                    direct_names === nothing || push!(direct_names, exposed)
                end
            end
            continue
        end
        if spec isa Expr && spec.head === :as
            exposed = _import_leaf(spec)
            if exposed !== nothing
                push!(names_out, exposed)
                direct_names === nothing || push!(direct_names, exposed)
            end
            continue
        end
        parts = spec isa Expr && spec.head === :. ? spec.args : Any[spec]
        leaf = last(parts)
        leaf = leaf isa QuoteNode ? leaf.value : leaf
        if leaf isa Symbol
            push!(names_out, leaf)
            direct_names === nothing || push!(direct_names, leaf)
            module_names === nothing || push!(module_names, leaf)
        end

        # `using Foo` (unlike `import Foo`) also introduces exported names. Ask
        # the notebook workspace that successfully evaluated the using-cell;
        # the exporter may use an isolated process/environment where Foo is not
        # loaded (or even loadable).
        ex.head === :using || continue
        modexpr = _workspace_module_expr(spec)
        modexpr === nothing && continue
        here_expr = Expr(:macrocall, Symbol("@__MODULE__"), LineNumberNode(0))
        query = :(let m = $modexpr, here = $here_expr
                      Tuple{Symbol,Bool}[(n, Base.binding_module(m, n) === m)
                          for n in names(m; all=false, imported=false)
                          if Base.isexported(m, n) && isdefined(m, n) &&
                             isdefined(here, n) &&
                             Base.binding_module(here, n) === Base.binding_module(m, n)]
                  end)
        exported = try
            Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook),
                query)
        catch
            analysis_status === nothing || (analysis_status[] = false)
            nothing
        end
        if exported isa AbstractVector
            for item in exported
                item isa Tuple && length(item) == 2 || continue
                name, direct = item
                name isa Symbol || continue
                push!(names_out, name)
                direct === true && direct_names !== nothing &&
                    push!(direct_names, name)
            end
        end
    end
    names_out
end

"Whether one indexed import can supply a reference unresolved by Pluto."
function _import_relevant(entry, unresolved::Set{Symbol}, direct_providers=Set{Symbol}())
    # A failed import may have installed some bindings before throwing. Do not
    # let those leftovers poison another island through an exported-name
    # collision. A direct `Pkg.name` reference still selects the module itself.
    if !entry.cell_succeeded
        return !isdisjoint(entry.module_names, unresolved)
    end
    matched = intersect(entry.names, unresolved)
    for name in collect(matched)
        name in direct_providers && !(name in entry.direct_names) &&
            !entry.compiler_available && delete!(matched, name)
    end
    !isempty(matched) && return true
    # If a successfully-evaluated plain using could not be introspected, retain
    # the old conservative behavior for compatibility. Never broaden an errored
    # import: that recreates the unrelated-package poisoning this index avoids.
    !entry.analysis_ok && entry.cell_succeeded &&
        entry.expr.head === :using && !isempty(unresolved)
end

"References in a cell and its upstream closure which Pluto cannot associate
with an assigning cell. These are the only names for which import fallback is
needed (Base/Core names harmlessly remain unmatched)."
function _unresolved_references(topology, cell::Cell)::Set{Symbol}
    refs = Set{Symbol}()
    for c in vcat(_upstream_closure(topology, cell), [cell])
        union!(refs, topology.nodes[c].references)
    end
    unresolved = Set{Symbol}()
    for name in refs
        isempty(PlutoDependencyExplorer.where_assigned(topology, Set([name]))) &&
            push!(unresolved, name)
    end
    # These bindings are installed in every compile sandbox. Leaving them in
    # the candidate set can falsely select a package that merely re-exports a
    # Base/Core/Markdown/InteractiveUtils name such as `show` or `length`.
    for mod in (Base, Core, Markdown, InteractiveUtils)
        supplied = Symbol[n for n in names(mod; all=false, imported=false)
                          if Base.isexported(mod, n)]
        push!(supplied, nameof(mod))
        setdiff!(unresolved, supplied)
    end
    unresolved
end

"Analyze each notebook import once. Workspace queries cross Pluto's execution
boundary, so indexing avoids O(target cells × import cells) remote evaluations."
function _notebook_import_index(session, notebook, original_state=nothing;
                                env_dir=nothing)
    _sget(d, k, default) = try d[k] catch; default end
    function cell_succeeded(cell)
        original_state === nothing && return true
        results = _sget(original_state, "cell_results", Dict())
        result = something(_sget(results, cell.cell_id, nothing),
                           _sget(results, string(cell.cell_id), nothing), Some(nothing))
        result === nothing && return false
        mime = string(_sget(_sget(result, "output", Dict()), "mime", ""))
        mime != "application/vnd.pluto.stacktrace+object"
    end
    entries = NamedTuple[]
    prev_load_path = copy(LOAD_PATH)
    env_dir !== nothing && pushfirst!(LOAD_PATH, env_dir)
    import_available(ex) = all(ex.args) do spec
        modspec = _import_module_spec(spec)
        # Relative modules are notebook-local rather than packages. Retain them
        # and let the normal compiler/reporting path decide their support.
        modspec isa Expr && modspec.head === :. && !isempty(modspec.args) &&
            first(modspec.args) === :. && return true
        root = modspec isa Expr && modspec.head === :. ? first(modspec.args) : modspec
        root = root isa QuoteNode ? root.value : root
        root in (:Base, :Core, :Main) && return true
        root isa Symbol && Base.find_package(string(root)) !== nothing
    end
    try
    for cell in notebook.cells
        ex = _parse_cell(cell; notebook_path=notebook.path)
        ex === nothing && continue
        preamble, _ = _split_preamble(ex)
        for import_expr in preamble
            import_expr isa Expr && import_expr.head in (:using, :import) || continue
            status = Ref(true)
            direct = Set{Symbol}()
            modules = Set{Symbol}()
            push!(entries, (cell=cell, expr=import_expr,
                            names=_import_names(session, notebook, import_expr;
                                                analysis_status=status,
                                                direct_names=direct,
                                                module_names=modules),
                            direct_names=direct, module_names=modules,
                            analysis_ok=status[], cell_succeeded=cell_succeeded(cell),
                            compiler_available=import_available(import_expr)))
        end
    end
    finally
        empty!(LOAD_PATH)
        append!(LOAD_PATH, prev_load_path)
    end
    entries
end

# ─────────────────────────────────────────────────────────────────────────────
# Dependency walking
# ─────────────────────────────────────────────────────────────────────────────

"Cells (excluding bind cells) whose definitions `cell` transitively needs."
function _upstream_closure(topology, cell::Cell)::Vector{Cell}
    seen = Set{Cell}()
    frontier = [cell]
    while !isempty(frontier)
        c = pop!(frontier)
        refs = topology.nodes[c].references
        ups = PlutoDependencyExplorer.where_assigned(topology, refs)
        for u in ups
            (u === cell || u in seen) && continue
            is_bind_cell(u) && continue   # bonds are parameters — stop here
            push!(seen, u)
            push!(frontier, u)
        end
    end
    order = PlutoDependencyExplorer.topological_order(topology, collect(seen))
    [c for c in order.runnable if c in seen]
end

"All cells downstream of the group's bonds (the cells an island must repaint)."
function _dependent_cells(topology, bond_names::Vector{Symbol})::Vector{Cell}
    first_layer = PlutoDependencyExplorer.where_referenced(topology, Set(bond_names))
    rest = Pluto.MoreAnalysis.downstream_recursive(topology, first_layer)
    chain = union(Set(first_layer), rest)
    order = PlutoDependencyExplorer.topological_order(topology, collect(chain))
    [c for c in order.runnable if c in chain]
end

# ─────────────────────────────────────────────────────────────────────────────
# md"…" sentinel splicing (Tier-2)
# ─────────────────────────────────────────────────────────────────────────────

const _SLOT = "QQXISLANDSLOT"   # survives markdown rendering verbatim

"""
Replace `\$(expr)` / `\$var` interpolations in the RAW source of an md\"…\" cell
with a sentinel, returning (sentineled_code, slot_exprs). `should(expr)` decides
PER interpolation whether to sentinelize it (→ a compiled `string(slot)` hole) or
leave it verbatim in the source (→ baked natively into the rendered skeleton). The
default sentinelizes everything; bond-aware callers pass a reactivity predicate so
bond-INDEPENDENT interpolations (constants, static nested markdown) bake correctly
in-context instead of being mis-rendered through `string()`.
"""
function _sentinelize_interpolations(code::String, should::Function=(_ -> true);
                                     slots::Vector=Expr[])
    out = IOBuffer()
    i = firstindex(code)
    n = lastindex(code)
    while i <= n
        c = code[i]
        if c == '\\' && i < n
            j = nextind(code, i)
            print(out, c, code[j])
            i = j < n ? nextind(code, j) : n + 1
            continue
        elseif c == '$' && i < n
            j = nextind(code, i)
            if code[j] == '('
                k = _find_matching_paren(code, j)
                if k !== nothing && k > j
                    inner = code[nextind(code, j):prevind(code, k)]
                    ex = Meta.parse(inner; raise=false)
                    if should(ex)
                        if _is_markdownish(ex)
                            print(out, "\$(", _nested_md_resentinelize(inner, should, slots), ")")
                        else
                            push!(slots, Expr(:block, ex))
                            print(out, _SLOT, length(slots), "QQ")
                        end
                    else
                        print(out, code[i:k])   # "$(...)" verbatim -> bakes natively
                    end
                    i = k < n ? nextind(code, k) : n + 1
                    continue
                end
            elseif code[j] == '_' || isletter(code[j])
                k = j
                while k <= n && (code[k] == '_' || isletter(code[k]) || isdigit(code[k]) || code[k] == '!')
                    k = nextind(code, k)
                end
                name = code[j:prevind(code, k)]
                if should(Symbol(name))
                    push!(slots, Expr(:block, Symbol(name)))
                    print(out, _SLOT, length(slots), "QQ")
                else
                    print(out, code[i:prevind(code, k)])   # "$name" verbatim
                end
                i = k
                continue
            end
        end
        print(out, c)
        i = nextind(code, i)
    end
    (String(take!(out)), slots)
end

"Rewrite the SOURCE of a markdown-valued interpolation (e.g. `keep_working(md\"...\")`)
so ALL nested md\"...\" / md\"\"\"...\"\"\" literals have their own interpolations
bond-aware-sentinelized in place in left-to-right document order."
function _nested_md_resentinelize(src::AbstractString, should::Function, slots::Vector)
    s = String(src)
    out = IOBuffer()
    pos = firstindex(s)
    n_bytes = ncodeunits(s)
    re_triple = r"md\"\"\"(.*?)\"\"\""s
    re_single = r"md\"((?:\\.|[^\"\\])*)\""s
    while pos <= n_bytes
        m_tri = match(re_triple, s, pos)
        m_sng = match(re_single, s, pos)
        m = if m_tri === nothing
            m_sng
        elseif m_sng === nothing
            m_tri
        else
            m_tri.offset <= m_sng.offset ? m_tri : m_sng
        end
        if m === nothing
            print(out, SubString(s, pos))
            break
        end
        qo, qc = m === m_tri ? ("md\"\"\"", "\"\"\"") : ("md\"", "\"")
        if m.offset > pos
            print(out, s[pos:prevind(s, m.offset)])
        end
        inner2, _ = _sentinelize_interpolations(String(m.captures[1]), should; slots=slots)
        print(out, qo, inner2, qc)
        pos = m.offset + ncodeunits(m.match)
    end
    String(take!(out))
end

"Is this cell a plain md\"…\" macrocall cell?"
function _is_md_cell(ex)
    ex isa Expr && ex.head === :macrocall && !isempty(ex.args) &&
        (ex.args[1] === Symbol("@md_str") ||
         (ex.args[1] isa GlobalRef && ex.args[1].name === Symbol("@md_str")))
end

"""
Render the sentineled markdown in the live workspace → HTML skeleton segments.
Returns `nothing` if rendering fails or sentinels were mangled.
"""
function _md_skeleton(session::ServerSession, notebook::Notebook, sentineled_code::String, n_slots::Int)
    render_expr = Meta.parse("repr(MIME\"text/html\"(), $(sentineled_code))"; raise=false)
    render_expr isa Expr && render_expr.head in (:error, :incomplete) && return nothing
    html = try
        Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook), render_expr)
    catch
        return nothing
    end
    html isa String || return nothing
    _split_sentinels(html, n_slots)
end

"Split rendered `html` on the `n_slots` ordered sentinels into `n_slots+1`
static segments; `nothing` if any sentinel didn't survive rendering verbatim."
function _split_sentinels(html::AbstractString, n_slots::Int)
    segments = String[]
    rest = html
    for k in 1:n_slots
        marker = "$(_SLOT)$(k)QQ"
        parts = split(rest, marker; limit=2)
        length(parts) == 2 || return nothing   # slot rendered non-verbatim
        push!(segments, String(parts[1]))
        rest = parts[2]
    end
    push!(segments, String(rest))
    segments
end

# ─────────────────────────────────────────────────────────────────────────────
# Generalized HTML skeleton — interactive-feedback cells (Tier-3)
#
# The flat md"…" path above renders ONE markdown macrocall. Interactive feedback
# cells are richer: `if <bond-cond> correct(md"…\$x…") else keep_working(md"…") end`
# (the PlutoTeachingTools correct/almost/keep_working/hint admonition pattern). The
# markdown STRUCTURE switches on bond arithmetic and, within a branch, is fixed —
# only scalars interpolate. So we never COMPILE markdown: render each branch's
# skeleton ONCE in the live workspace (full Markdown stdlib, native), bake the HTML
# around sentinels, and compile only the branch conditions + `string(scalar)`.
# Bond-INDEPENDENT interpolations (incl. constant nested admonitions) stay baked in
# the skeleton; bond-DEPENDENT markdown-valued slots recurse. The differential
# oracle is the backstop for any rendering the splice doesn't reproduce.
# ─────────────────────────────────────────────────────────────────────────────

"Names that vary with the group's bonds: the bonds themselves plus everything any
bond-dependent (downstream) cell defines. An interpolation touching one of these
is recomputed; everything else is constant and bakes into the skeleton."
function _reactive_names(topology, bond_names::Vector{Symbol}, dep_cells)::Set{Symbol}
    names = Set{Symbol}(bond_names)
    for c in dep_cells
        for d in topology.nodes[c].definitions
            push!(names, d)
        end
    end
    names
end

"Unwrap `_sentinelize_interpolations`' `:block`-wrapped slot to its inner expr."
_slot_inner(slot) = (slot isa Expr && slot.head === :block && length(slot.args) == 1) ?
                    slot.args[1] : slot

"Reactive if `ex` references a reactive name directly OR through a `\$…`
interpolation inside an md\"…\" literal (those live as TEXT in the macrocall's
string arg, invisible to a plain AST walk — so peer into them)."
function _expr_is_reactive(ex, reactive::Set{Symbol})
    _refs_any(ex, reactive) && return true
    if _is_md_cell(ex)
        idx = findlast(a -> a isa AbstractString, (ex::Expr).args)
        idx === nothing && return false
        _, sl = _sentinelize_interpolations(String(ex.args[idx]))
        return any(s -> _expr_is_reactive(_slot_inner(s), reactive), sl)
    end
    if ex isa Expr
        return any(a -> _expr_is_reactive(a, reactive), ex.args)
    end
    false
end

"Does this slot value render as nested MARKDOWN (md\"…\" or a wrapper call whose
arg is md\"…\", e.g. `correct(md\"…\")`) — needing HTML rendering, not `string()`?"
function _is_markdownish(ex)
    ex = _slot_inner(ex)
    _is_md_cell(ex) && return true
    if ex isa Expr && ex.head in (:call, :if, :elseif, :block, :tuple, :vect, :&&, :||)
        start = ex.head === :call ? 2 : 1
        return any(a -> _is_markdownish(a), ex.args[start:end])
    end
    false
end

"Bond-aware-sentinelize every md\"…\" literal inside `ex` (in document order),
returning (rewritten_ast, slots). Reactive interpolations become sentineled slots;
bond-independent ones stay verbatim and bake when the leaf is rendered."
function _sentinelize_md_ast(ex, reactive::Set{Symbol})
    slots = Expr[]
    walk(e) = begin
        if _is_md_cell(e)
            args = copy((e::Expr).args)
            idx = findlast(a -> a isa AbstractString, args)
            if idx !== nothing
                s2, sl = _sentinelize_interpolations(String(args[idx]),
                                                     inner -> _expr_is_reactive(inner, reactive))
                args[idx] = s2
                append!(slots, sl)
            end
            Expr(e.head, args...)
        elseif e isa Expr
            Expr(e.head, map(walk, e.args)...)
        else
            e
        end
    end
    (walk(ex), slots)
end

"Render one leaf (md\"…\" or wrapper(md\"…\")) to a body-string expr via the
render-once-splice skeleton. `nothing` if it has no reactive slot (caller bakes it
whole) or a sentinel didn't survive rendering verbatim."
function _leaf_html_expr(session::ServerSession, notebook::Notebook, leaf, reactive::Set{Symbol})
    sent_ast, slots = _sentinelize_md_ast(leaf, reactive)
    isempty(slots) && return nothing
    render_expr = :(repr(MIME"text/html"(), $sent_ast))
    html = try
        Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook), render_expr)
    catch
        return nothing
    end
    html isa String || return nothing
    segs = _split_sentinels(html, length(slots))
    segs === nothing && return nothing
    parts = Any[segs[1]]
    for (k, slot) in enumerate(slots)
        push!(parts, _slot_str_expr(session, notebook, slot, reactive))
        push!(parts, segs[k + 1])
    end
    foldl((a, b) -> :($a * $b), parts)
end

"A reactive slot → its body-string expr. After bond-aware sentinelization every
remaining slot is a SCALAR leaf (reactive nested markdown keeps its wrapper verbatim
and is recursed in-place during sentinelization, so it never reaches here), so this
is just `string(scalar)`."
_slot_str_expr(session::ServerSession, notebook::Notebook, slot, reactive::Set{Symbol}) =
    :(string($(_slot_inner(slot))))

"Render a STATIC leaf (no reactive slots) to its baked HTML string. Returns the
literal HTML `String` (a valid string-valued skeleton leaf) or `nothing`. Used for
conditional-reveal feedback cells whose CONDITION is reactive but whose branch
CONTENT is constant markdown — those branches carry no slot, so `_leaf_html_expr`
declines them; we bake them whole here so only the condition compiles to wasm."
function _static_leaf_html(session::ServerSession, notebook::Notebook, leaf)
    render_expr = :(repr(MIME"text/html"(), $leaf))
    html = try
        Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook), render_expr)
    catch
        return nothing
    end
    html isa String ? html : nothing
end

"Turn a text/html cell body expr into a body-string expr: `if/elseif/else` becomes a
conditional over per-branch skeletons (conditions stay, compiled to wasm); leaves go
through `_leaf_html_expr`. `nothing` if any branch can't be skeletonized."
function _html_skeleton_expr(session::ServerSession, notebook::Notebook, ex,
                             reactive::Set{Symbol}; allow_static::Bool=false)
    if ex isa Expr && ex.head in (:if, :elseif)
        # Branch CONTENT may be static (the reactive part is the condition, which
        # stays and compiles to wasm) — allow each branch to bake itself whole.
        thenx = _html_skeleton_expr(session, notebook, ex.args[2], reactive; allow_static=true)
        thenx === nothing && return nothing
        elsex = length(ex.args) >= 3 ?
                _html_skeleton_expr(session, notebook, ex.args[3], reactive; allow_static=true) : ""
        elsex === nothing && return nothing
        return Expr(:if, ex.args[1], thenx, elsex)
    elseif ex isa Expr && ex.head === :block
        reals = filter(a -> !(a isa LineNumberNode), ex.args)
        length(reals) == 1 &&
            return _html_skeleton_expr(session, notebook, reals[1], reactive; allow_static=allow_static)
        return nothing   # multi-statement branch: not a pure render leaf
    else
        leaf = _leaf_html_expr(session, notebook, ex, reactive)
        leaf !== nothing && return leaf
        # Static leaf (no reactive slot): bake it whole, but only inside a reactive
        # conditional — a top-level static cell is baked by the caller, not here.
        allow_static || return nothing
        return _static_leaf_html(session, notebook, ex)
    end
end

# ─────────────────────────────────────────────────────────────────────────────
# Per-cell plan
# ─────────────────────────────────────────────────────────────────────────────

"Rewrite a cell's body exprs so the cell's VALUE lands in `val_sym`."
function _capture_value!(
    stmts::Vector{Any},
    body::Vector{Any},
    val_sym::Symbol;
    lines::AbstractVector=Union{Nothing,LineNumberNode}[],
)
    isempty(body) && return false
    for (i, ex) in enumerate(body)
        if i <= length(lines) && lines[i] !== nothing
            push!(stmts, lines[i])
        end
        last = i == length(body)
        if last
            if ex isa Expr && ex.head === :(=) && ex.args[1] isa Symbol
                push!(stmts, ex)
                push!(stmts, :($val_sym = $(ex.args[1])))
            else
                push!(stmts, :($val_sym = $ex))
            end
        else
            push!(stmts, ex)
        end
    end
    true
end

function _plan_cell(
    session::ServerSession,
    notebook::Notebook,
    topology,
    cell::Cell,
    bond_names::Vector{Symbol},
    arg_types::Vector{DataType},
    original_state::Dict,
    bakes::Vector=Any[nothing for _ in bond_names],
    import_index=_notebook_import_index(session, notebook, original_state),
)::Tuple{CellPlan,Vector{Expr}}
    id = cell.cell_id
    # Full UUID (dashes stripped) — a 12-char prefix can COLLIDE between cells
    # (e.g. hand-edited near-duplicate UUIDs), making two compiled cells share one
    # wasm export so one silently overwrites the other. The full id is unique.
    export_name = "cellbody_" * replace(string(id), "-" => "")
    # cell_results is keyed by UUID in-process (notebook_to_js) but by String
    # after a msgpack round-trip (statefile) — accept either. Values may be
    # Pluto ImmutableMarker wrappers (AbstractDict with getindex but no get).
    _sget(d, k, default) = try d[k] catch; default end
    crs = _sget(original_state, "cell_results", Dict())
    cr = something(_sget(crs, id, nothing), _sget(crs, string(id), nothing), Some(nothing))
    mime = cr === nothing ? "?" : string(_sget(_sget(cr, "output", Dict()), "mime", "?"))

    fail(reasons...) = (CellPlan(; cell_id=id, mime, export_name, fn_expr=nothing, ok=false,
                                  reasons=collect(String, reasons)), Expr[])

    cr === nothing && return fail("cell has no output in original state")
    is_bind_cell(cell) && return fail("dependent cell re-defines a bond (bond-defines-bond): unsupported")

    ex = _parse_cell(cell; notebook_path=notebook.path)
    ex === nothing && return fail("cell failed to parse")

    # Output-suppressed cells (`…;`) render to an EMPTY body natively — Pluto
    # hides them. A bond-DEPENDENT suppressed cell (`x = f(bond);` scaffolding)
    # would otherwise ship a value-DISPLAY island that mismatches native "" — a
    # systemic gap across notebooks. Emit a minimal empty-string island that
    # ignores its inputs (the cell's VALUE is still recomputed by the downstream
    # cells that actually use it, via their own preambles). No preamble here, so
    # it can't trap on upstream code it never needed to display.
    native_body = _sget(_sget(cr, "output", Dict()), "body", nothing)
    if native_body isa String && isempty(strip(native_body)) &&
       mime != "application/vnd.pluto.stacktrace+object"
        sup_args = Expr[]
        for (n, t, bake) in zip(bond_names, arg_types, bakes)
            push!(sup_args, Expr(:(::), bake === nothing ? n : Symbol("__", n, "_key"), t))
        end
        sup_fn = Expr(:function, Expr(:tuple, sup_args...), Expr(:block, :(return "")))
        return (CellPlan(; cell_id=id, mime, export_name, fn_expr=sup_fn,
                         ok=true, body_kind=:string), Expr[])
    end

    # Gather upstream code (topo order), splitting out preamble exprs.
    # `bonds` are recompute-fn parameters: a definition that closes over one
    # stays in the body (where the bond is in scope), everything else hoists.
    bonds = Set(bond_names)
    # cells downstream of THIS group's bonds are bond-DEPENDENT; everything else
    # in the upstream closure is bond-independent and eligible for export-time
    # value-baking (partial evaluation).
    dep_set = Set(_dependent_cells(topology, bond_names))
    preamble = Expr[]
    stmts = Any[]
    for up in _upstream_closure(topology, cell)
        upex = _parse_cell(up; notebook_path=notebook.path)
        upex === nothing && return fail("upstream cell $(up.cell_id) failed to parse")
        pre, body, ulines = _split_preamble_with_lines(upex, bonds)
        append!(preamble, pre)
        # bond-independent + all-bakeable -> bake the values, drop the producer
        baked = up in dep_set ? nothing : _try_bake_cell(session, notebook, up, topology)
        if baked === nothing
            for (i, stmt) in enumerate(body)
                if i <= length(ulines) && ulines[i] !== nothing
                    push!(stmts, ulines[i])
                end
                push!(stmts, stmt)
            end
        else
            append!(stmts, baked)
        end
    end

    # C-P12: `using` cells are not reliably in the upstream closure —
    # where_assigned can't see the soft-scope names a plain `using Pkg`
    # provides (e.g. Collatz's hailstone_sequence), so cells whose only
    # non-bond upstream is a using-cell got an EMPTY preamble and the
    # sandbox lacked the packages. Package loading is idempotent: hoist
    # import expressions that can supply an unresolved name in this cell's
    # upstream closure. This avoids making an unrelated unavailable package a
    # group-level preamble failure. Plain `using` retains a safe fallback via
    # exports of modules already loaded by the successfully-run notebook.
    unresolved = _unresolved_references(topology, cell)
    direct_providers = Set{Symbol}()
    for entry in import_index
        entry.cell_succeeded && union!(direct_providers, entry.direct_names)
    end
    for entry in import_index
            nc, pe = entry.cell, entry.expr
            _import_relevant(entry, unresolved, direct_providers) || continue

            push!(preamble, pe)
    end

    # The target cell itself -> value capture + body strategy
    pre_t, body_t, body_t_lines = _split_preamble_with_lines(ex, bonds)
    append!(preamble, pre_t)
    val = gensym(:cellval)

    body_kind = :string
    # Generalized HTML skeleton: handles flat md"…", wrapper(md"…"), and
    # `if/elseif/else` feedback cells uniformly — renders markdown structure once
    # in the workspace, compiling only branch conditions + `string(scalar)` slots.
    # The left-folded binary `*` chains it builds compile fine (n-ary string `*`
    # with ≥4 operands traps in WasmTarget — WASM_FINDINGS.md).
    reactive = _reactive_names(topology, bond_names, dep_set)
    # Also attempt the skeleton for cells that ERRORED at the initial bond value
    # (stacktrace mime). A no-initial-value bond (e.g. a raw `html"<input
    # type=range>"`) leaves the workspace bond `missing`, so a feedback cell like
    # `if pieces(n) == … md"…" else md"…" end` throws `if missing` and renders as
    # a stacktrace at the initial state — but its markdown STRUCTURE skeletonizes
    # fine (each branch leaf renders with the bond interpolations sentinelized; the
    # bond is never evaluated). Without this the cell falls to _plain_body →
    # `string(::MD)` → Markdown.plain dynamic dispatch, which traps (unreachable)
    # in wasm. If the skeleton can't render, we fall through to the mime handling.
    skeleton = (length(body_t) == 1 &&
                mime in ("text/html", "application/vnd.pluto.stacktrace+object")) ?
               _html_skeleton_expr(session, notebook, body_t[1], reactive) : nothing
    body_string_expr = if skeleton !== nothing
        skeleton
    elseif mime == "text/plain"
        _capture_value!(stmts, body_t, val; lines=body_t_lines) || return fail("empty cell body")
        # Pluto's text/plain body is repr-flavoured: bare Strings render WITH
        # quotes/escapes. The function object is interpolated directly so the
        # sandbox eval resolves it regardless of module context.
        :($(_plain_body)($val))
    elseif mime == "text/html"
        # non-md HTML cells: support values that ARE html wrappers (html"…" →
        # Docs.HTML{String}) or raw strings; anything needing real show()
        # machinery probe-fails honestly at compile
        _capture_value!(stmts, body_t, val; lines=body_t_lines) || return fail("empty cell body")
        :($(_html_body)($val))
    elseif mime == "application/vnd.pluto.stacktrace+object"
        # the cell ERRORED in the headless initial run (e.g. missing bond) —
        # optimistically render text/plain; initial verify is skipped for
        # synthetic groups and the oracle judges real values
        _capture_value!(stmts, body_t, val; lines=body_t_lines) || return fail("empty cell body")
        :($(_plain_body)($val))
    elseif mime == "image/png"
        # C-P1: matrix-of-color cells — the probe in compile.jl replaces the
        # honest _png_body fallback with a pixel-pushing render wrapper
        _capture_value!(stmts, body_t, val; lines=body_t_lines) || return fail("empty cell body")
        :($(_png_body)($val))
    elseif mime == "application/vnd.pluto.tree+object"
        _capture_value!(stmts, body_t, val; lines=body_t_lines) || return fail("empty cell body")
        # raw value out; compile-time discovers the concrete type and attaches
        # the bridge read descriptor (leaf/shape gates live in compile)
        body_kind = :tree
        val
    else
        return fail("unsupported output mime $(mime)")
    end

    # Baked bonds take the raw client value as their parameter (named distinctly)
    # and rebind the bond name either via a spliced finite key=>value table or via
    # a compiled Julia transform function `(:fn, fn_sym)` at the top of the body;
    # non-baked bonds are typed parameters as usual.
    args = Expr[]
    bake_inject = Any[]
    for (n, t, bake) in zip(bond_names, arg_types, bakes)
        if bake === nothing
            push!(args, Expr(:(::), n, t))
        elseif bake isa Tuple && length(bake) == 2 && bake[1] === :fn
            rawarg = Symbol("__", n, "_raw")
            push!(args, Expr(:(::), rawarg, t))
            push!(bake_inject, Expr(:(=), n, Expr(:call, bake[2], rawarg)))
        else
            keyarg = Symbol("__", n, "_key")
            push!(args, Expr(:(::), keyarg, t))
            push!(bake_inject, Expr(:(=), n, _bake_select_expr(keyarg, bake)))
        end
    end
    cell_lnn = LineNumberNode(1, Symbol(_cell_filename(cell; notebook_path=notebook.path)))
    fn_body = Any[cell_lnn]
    append!(fn_body, bake_inject)
    append!(fn_body, stmts)
    if skeleton !== nothing
        skel_lnn = !isempty(body_t_lines) && body_t_lines[1] !== nothing ? body_t_lines[1] : cell_lnn
        push!(fn_body, skel_lnn)
    end
    push!(fn_body, :(return $body_string_expr))
    fn_expr = Expr(:function, Expr(:tuple, args...), Expr(:block, fn_body...))

    (CellPlan(; cell_id=id, mime, export_name, fn_expr, ok=true, body_kind), preamble)
end

"text/html body for value-is-markup cells (html\"…\" wrappers, raw strings)."
_html_body(v::Base.Docs.HTML{String})::String = v.content
_html_body(v::AbstractString)::String = String(v)
# anything else needs show(io, MIME"text/html", v) — not wasm-compilable;
# typed to fail inference/probe rather than silently mis-render
_html_body(v) = error("text/html rendering of $(typeof(v)) unsupported")

"Pluto text/plain body semantics: strings repr-quoted, everything else string()."
_plain_body(x)::String = string(x)
# Concrete Type values (e.g. `typeof(x)` in a reactive cell) format via Base.show(::IO, ::Type)
# reflection machinery, which traps in WasmGC. Constant-fold the exact Julia `string(T)` string.
@generated _plain_body(::Type{T}) where {T} = Expr(:quote, string(T))
# escape_string traps `unreachable` in wasm (WASM_FINDINGS #4) — two-arg
# replace steps compile cleanly to trim-safe calls while preserving string escapes.
function _plain_body(s::String)::String
    t = replace(s, "\\" => "\\\\")
    t = replace(t, "\"" => "\\\"")
    t = replace(t, "\n" => "\\n")
    t = replace(t, "\r" => "\\r")
    t = replace(t, "\t" => "\\t")
    t = replace(t, "\$" => "\\\$")
    return "\"" * t * "\""
end

# ─────────────────────────────────────────────────────────────────────────────
# Raw-HTML widget introspection — bonds with no initial_value/possible_values
# (plain `html"<input …>"` elements, and combine()-style multi-input widgets).
# Parse the widget's RENDERED html the way Pluto's own frontend reads it:
# range/number → min:step:max numeric domain, checkbox → Bool. Gives these
# bonds a verifiable domain — the oracle samples it like any finite widget.
#
# The html comes from the bond-defining cell's output when it has one — but a
# `x = @bind y widget;` cell SUPPRESSES output (text/plain, no html). The
# reliable source is the workspace's own bond registry: render the registered
# element exactly like Pluto does (_bond_element_html).
# ─────────────────────────────────────────────────────────────────────────────

"Render a bond's registered element to html inside the workspace (the element
itself usually can't cross the Malt boundary; its html always can)."
function _bond_element_html(session, notebook, bond_name::Symbol)
    h = try
        Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook),
            # PlutoRunner's own iocontext: without it, PlutoUI widgets (combine
            # et al.) render their "update Pluto" fallback instead of the inputs
            :(let el = get(Main.PlutoRunner.registered_bond_elements, $(QuoteNode(bond_name)), nothing)
                  el === nothing ? nothing :
                  repr(MIME"text/html"(), el; context=Main.PlutoRunner.default_iocontext)
              end))
    catch
        nothing
    end
    h isa String ? h : nothing
end

function _widget_introspect(original_state, topology, bond_name::Symbol)
    cells = PlutoDependencyExplorer.where_assigned(topology, Set([bond_name]))
    isempty(cells) && return nothing
    _sget(d, k, default) = try d[k] catch; default end
    crs = _sget(original_state, "cell_results", Dict())
    id = cells[1].cell_id
    cr = something(_sget(crs, id, nothing), _sget(crs, string(id), nothing), Some(nothing))
    cr === nothing && return nothing
    body = _sget(_sget(cr, "output", Dict()), "body", nothing)
    body isa String || return nothing
    _introspect_widget_html(body)
end

function _html_attr(tag::AbstractString, name::AbstractString)
    for pat in (
        Regex("\\b$(name)\\s*=\\s*\"([^\"]*)\"", "i"),
        Regex("\\b$(name)\\s*=\\s*'([^']*)'", "i"),
        Regex("\\b$(name)\\s*=\\s*([^\\s\"'>/]+)", "i"),
    )
        m = match(pat, tag)
        m !== nothing && return String(m.captures[1])
    end
    nothing
end

_has_html_attr(tag::AbstractString, name::AbstractString)::Bool =
    occursin(Regex("(?:^|[\\s/])$(name)(?=[\\s=/>]|\$)", "i"), tag)

_unescape_html_basic(s::AbstractString) =
    replace(replace(replace(replace(replace(String(s),
        "&lt;" => "<"), "&gt;" => ">"), "&quot;" => "\""), "&#39;" => "'"), "&amp;" => "&")

"Parse ONE <select>...</select> block: options' values (or option text when
value= is omitted) are the domain (strings)."
function _introspect_select(selhtml::AbstractString)
    opts = String[]
    selected_opts = String[]
    for om in eachmatch(r"<option\b([^>]*)>(.*?)</option>"is, selhtml)
        attrs = om.captures[1]
        inner = _unescape_html_basic(strip(replace(om.captures[2], r"<[^>]+>" => "")))
        val = something(_html_attr(attrs, "value"), inner)
        push!(opts, val)
        _has_html_attr(attrs, "selected") && push!(selected_opts, val)
    end
    if isempty(opts)
        for om in eachmatch(r"<option\b([^>]*)>([^<]*)"i, selhtml)
            attrs = om.captures[1]
            val = something(_html_attr(attrs, "value"), _unescape_html_basic(strip(om.captures[2])))
            isempty(val) && _html_attr(attrs, "value") === nothing && continue
            push!(opts, val)
            _has_html_attr(attrs, "selected") && push!(selected_opts, val)
        end
    end
    isempty(opts) && return nothing
    sel_hdr = match(r"^<select\b([^>]*)>"i, selhtml)
    is_multiple = sel_hdr !== nothing && _has_html_attr(sel_hdr.captures[1], "multiple")
    if is_multiple
        dom = Any[Any[], [opts[1]]]
        length(opts) >= 2 && push!(dom, [opts[1], opts[2]])
        return (initial=Any[selected_opts...], domain=dom)
    end
    init = isempty(selected_opts) ? opts[1] : selected_opts[1]
    (initial=init, domain=opts)
end

function _introspect_textarea(tahtml::AbstractString)
    m = match(r"<textarea\b[^>]*>(.*?)</textarea>"is, tahtml)
    m === nothing && return nothing
    v0 = _unescape_html_basic(String(m.captures[1]))
    (initial=v0, domain=unique(Any[v0, "abc", "hello world", "123"]))
end

function _introspect_widget_html(body::String)
    # gather widgets in DOM order: <select>, <textarea>, and <input> outside selects/textareas
    sels = collect(eachmatch(r"<select\b.*?</select>"is, body))
    tas = collect(eachmatch(r"<textarea\b.*?</textarea>"is, body))
    excluded = vcat(sels, tas)
    inputs = [m for m in eachmatch(r"<input\b[^>]*>"i, body)
              if !any(s.offset <= m.offset < s.offset + ncodeunits(s.match) for s in excluded)]

    events = Tuple{Int,Symbol,Any}[]
    for m in sels
        push!(events, (m.offset, :select, m.match))
    end
    for m in tas
        push!(events, (m.offset, :textarea, m.match))
    end
    for m in inputs
        typ = lowercase(something(_html_attr(m.match, "type"), "text"))
        typ in ("submit", "reset") && continue
        push!(events, (m.offset, typ == "radio" ? :radio : :input, m.match))
    end
    sort!(events; by=first)
    isempty(events) && return nothing

    parsed = Any[]
    radio_groups = Dict{String,Vector{String}}()
    radio_selected = Dict{String,String}()
    radio_slots = Dict{String,Int}()
    for (_, kind, raw) in events
        if kind === :select
            push!(parsed, _introspect_select(raw))
        elseif kind === :textarea
            push!(parsed, _introspect_textarea(raw))
        elseif kind === :radio
            gname = something(_html_attr(raw, "name"), "__anon_radio")
            val = _html_attr(raw, "value")
            val === nothing && return nothing
            if !haskey(radio_slots, gname)
                radio_groups[gname] = String[]
                push!(parsed, (:__radio_placeholder, gname))
                radio_slots[gname] = length(parsed)
            end
            push!(radio_groups[gname], val)
            if _has_html_attr(raw, "checked") && !haskey(radio_selected, gname)
                radio_selected[gname] = val
            end
        else
            push!(parsed, _introspect_input_tag(raw))
        end
    end
    for (gname, slot) in radio_slots
        vals = radio_groups[gname]
        parsed[slot] = isempty(vals) ? nothing :
            (initial=get(radio_selected, gname, vals[1]), domain=vals)
    end
    any(isnothing, parsed) && return nothing
    length(parsed) == 1 && return parsed[1]
    # combine()-style multi-input widget: the client sends a VECTOR of child
    # values in DOM order (transform_value shapes it server-side). Domain is a
    # finite probe set: the initial combo + vary-one-child-at-a-time.
    initials = identity.(Any[p.initial for p in parsed])
    cap_per_child = max(2, fld(400, length(parsed)))
    combos = Any[initials]
    for (j, p) in enumerate(parsed)
        vals = _bounded_collect(p.domain, 10_000)
        length(vals) > cap_per_child && (vals = vals[round.(Int, range(1, length(vals); length=cap_per_child))])
        for val in vals
            isequal(val, initials[j]) && continue
            combo = copy(initials)
            combo[j] = val
            push!(combos, identity.(combo))
        end
    end
    (initial=initials, domain=combos)
end

"Parse ONE <input ...> tag into (initial, domain) — same rules as Pluto's Bond.js."
function _introspect_input_tag(tag::AbstractString)
    attr(name) = _html_attr(tag, name)
    typ = lowercase(something(attr("type"), "text"))
    if typ in ("range", "number")
        pnum(x, dflt) = x === nothing ? dflt : something(tryparse(Int64, x),
                                                         something(tryparse(Float64, x), dflt))
        lo = pnum(attr("min"), typ == "range" ? 0 : nothing)
        hi = pnum(attr("max"), typ == "range" ? 100 : nothing)
        st_raw = attr("step")
        st = st_raw == "any" ? 1.0 : pnum(st_raw, 1)
        (st isa Real && st <= 0) && return nothing
        if lo === nothing || hi === nothing
            typ == "range" && return nothing
            v0 = pnum(attr("value"), 0)
            candidates = v0 isa Int64 && (lo === nothing || lo isa Int64) && (hi === nothing || hi isa Int64) ?
                Any[v0, Int64(0), Int64(1), Int64(2), Int64(-1), Int64(10)] :
                Any[Float64(v0), 0.0, 1.0, 1.5, -2.25]
            dom = unique!(Any[c for c in candidates if (lo === nothing || c >= lo) && (hi === nothing || c <= hi)])
            isempty(dom) && (dom = Any[v0])
            return (initial=v0, domain=dom)
        end
        hi < lo && return nothing
        v0 = pnum(attr("value"), typ == "range" ? lo + div(hi - lo, 2) : lo)
        if lo isa Int64 && hi isa Int64 && st isa Int64 && v0 isa Int64
            return (initial=v0, domain=_bounded_collect(lo:st:hi, 10_000))
        else
            return (initial=Float64(v0), domain=_bounded_collect(Float64(lo):Float64(st):Float64(hi), 10_000))
        end
    elseif typ == "checkbox"
        return (initial=_has_html_attr(tag, "checked"), domain=[false, true])
    elseif typ in ("text", "search", "password", "email", "url")
        # free text: Bond.js sends .value (String). The domain is a PROBE SET —
        # native re-runs with these strings are valid ground truth, and the
        # runtime accepts arbitrary strings identically.
        v0 = something(attr("value"), "")
        return (initial=v0, domain=unique(Any[v0, "abc", "hello world", "123"]))
    elseif typ == "color"
        v0 = something(attr("value"), "#000000")
        return (initial=v0, domain=unique(Any[v0, "#ff0000", "#1a2b3c", "#ffffff"]))
    elseif typ == "date"
        # Bond.js sends valueAsDate -> msgpack Date ext -> Julia DateTime
        v0 = let a = attr("value")
            a === nothing ? Dates.DateTime(2026, 1, 1) :
                something(tryparse(Dates.DateTime, a * "T00:00:00"), Dates.DateTime(2026, 1, 1))
        end
        return (initial=v0,
                domain=unique(Any[v0, Dates.DateTime(2024, 6, 15), Dates.DateTime(2030, 12, 31)]))
    end
    nothing   # button/file etc: not introspectable in v1
end

# ─────────────────────────────────────────────────────────────────────────────
# Entry point
# ─────────────────────────────────────────────────────────────────────────────

"Connected components of the bond co-occurrence graph. `connections` maps each bond
to the bonds it DIRECTLY co-occurs with (Pluto's bound_variable_connections_graph);
those per-bond sets OVERLAP when a bond (e.g. a shared parameter used by every figure)
co-occurs with everything. Taking the distinct sets as groups then yields overlapping
groups, and a cell downstream of the shared bond lands in several of them — in the
ones missing its OTHER bonds it can't compile and poisons the whole island module.
Union the co-occurrence edges instead: one component = one island, each cell in
exactly one group. Disjoint-bond notebooks are unaffected (each cluster is its own
component); notebooks with a shared bond collapse to a single correct island."
function _bond_components(connections::Dict{Symbol,Vector{Symbol}})::Vector{Vector{Symbol}}
    parent = Dict{Symbol,Symbol}()
    root(x) = (parent[x] == x ? x : (parent[x] = root(parent[x])))
    for (k, vs) in connections
        get!(parent, k, k)
        for v in vs
            get!(parent, v, v)
        end
    end
    for (k, vs) in connections, v in vs
        rk, rv = root(k), root(v)
        rk == rv || (parent[rk] = rv)
    end
    comps = Dict{Symbol,Vector{Symbol}}()
    for k in keys(parent)
        push!(get!(comps, root(k), Symbol[]), k)
    end
    collect(values(comps))
end

"Inspect a bond whose domain wasn't tabulated (e.g. InfinitePossibilities or >1024 items) to see if it has a custom Bonds.transform_value method and, if so, whether we can extract its raw JS wire type, initial value, probe samples, and Wasm-compilable transform."
function _inspect_custom_bond_transform(session, notebook, n::Symbol)
    try
        Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook), :(let
            el = get(Main.PlutoRunner.registered_bond_elements, $(QuoteNode(n)), nothing)
            el === nothing && return nothing
            apd = get(Base.loaded_modules, Base.PkgId(Base.UUID("6e696c72-6542-2067-7265-42206c756150"), "AbstractPlutoDingetjes"), nothing)
            apd === nothing && return nothing
            Bonds = apd.Bonds
            m = try which(Bonds.transform_value, (typeof(el), Any)) catch; nothing end
            default_m = try which(Bonds.transform_value, (Any, Any)) catch; nothing end
            (m !== nothing && m !== default_m) || return nothing

            # Many standard PlutoUI widgets define Bonds.transform_value even when it is
            # effectively an identity on their domain (e.g. Slider(1:1:1000), NumberField())
            # or a positional Vector -> Tuple/NamedTuple wrapper whose children are identity
            # (e.g. PlutoUI.combine(Slider(1:100)...), which assets/shim.js already marshals
            # natively via the "fields" descriptor). Probe empirically before rejecting.
            if nameof(typeof(el)) !== :TransformedWidget
                _is_id(x) = try
                    tv = Bonds.transform_value(el, x)
                    typeof(tv) === typeof(x) && isequal(tv, x)
                catch
                    false
                end
                iv = try Bonds.initial_value(el) catch; missing end
                pv = try Bonds.possible_values(el) catch; nothing end
                # 1. Large finite collection (e.g. Slider(1:1:1000)): sample across domain without full materialization.
                if pv !== nothing && !(pv isa Symbol) && !(nameof(typeof(pv)) in (:InfinitePossibilities, :NotGiven))
                    samples = if pv isa AbstractVector
                        n_pv = length(pv)
                        if n_pv == 0
                            Any[]
                        elseif n_pv <= 5
                            Any[pv[i] for i in eachindex(pv)]
                        else
                            Any[pv[i] for i in unique(round.(Int, range(firstindex(pv), lastindex(pv); length=5)))]
                        end
                    else
                        _head = Any[]
                        for _x in pv
                            push!(_head, _x)
                            length(_head) >= 256 && break
                        end
                        length(_head) <= 5 ? _head : Any[_head[i] for i in unique(round.(Int, range(1, length(_head); length=5)))]
                    end
                    if !isempty(samples)
                        iv !== missing && push!(samples, iv)
                        all(_is_id, samples) && return nothing
                    end
                end
                # 2. Infinite-domain scalar (e.g. NumberField()): probe initial + typed samples.
                if iv !== missing
                    probes = if iv isa AbstractFloat
                        Any[iv, zero(iv), one(iv), convert(typeof(iv), 1.5), convert(typeof(iv), -2.25)]
                    elseif iv isa Integer && !(iv isa Bool)
                        Any[iv, zero(iv), one(iv), convert(typeof(iv), 2)]
                    elseif iv isa Bool
                        Any[false, true]
                    elseif iv isa AbstractString
                        Any[iv, "", "snapshot_probe"]
                    else
                        Any[]
                    end
                    if !isempty(probes) && all(_is_id, probes)
                        return nothing
                    end
                    # 3. Positional Vector -> Tuple/NamedTuple wrapper (e.g. PlutoUI.combine):
                    #    assets/shim.js's "fields" marshaler maps JS arrays positionally into
                    #    NamedTuple/Tuple structs, so pass through iff every child is identity.
                    if iv isa Union{Tuple, NamedTuple} && !isempty(iv)
                        raw0 = collect(Any, values(iv))
                        raw1 = Any[x isa Bool ? !x : (x isa Integer ? x + one(x) : (x isa AbstractFloat ? x + convert(typeof(x), 1.5) : x)) for x in raw0]
                        _fields_id(raw) = try
                            tv = Bonds.transform_value(el, raw)
                            tv isa typeof(iv) && length(tv) == length(raw) &&
                                all(((a, b),) -> typeof(a) === typeof(b) && isequal(a, b), zip(values(tv), raw))
                        catch
                            false
                        end
                        if _fields_id(raw0) && _fields_id(raw1)
                            return nothing
                        end
                    end
                end
            end

            cur = el
            n_layers = 0
            while nameof(typeof(cur)) === :TransformedWidget && hasproperty(cur, :x) && hasproperty(cur, :transform)
                cur = getproperty(cur, :x)
                n_layers += 1
            end
            inner_name = nameof(typeof(cur))
            inner_kind = :unknown
            raw_initial = nothing
            raw_samples = nothing
            slider_range = nothing
            if inner_name === :_ImgCoordinatePicker && hasproperty(cur, :default)
                inner_kind = :img_coord_picker
                d = getproperty(cur, :default)
                w, h, x, y = d === nothing ? (300.0, 300.0, 150.0, 150.0) :
                    (Float64(getproperty(d, :width)), Float64(getproperty(d, :height)),
                     Float64(getproperty(d, :x)), Float64(getproperty(d, :y)))
                raw_initial = Float64[w, h, x, y]
                raw_samples = Any[
                    Float64[w, h, x, y],
                    Float64[w, h, 0.2 * w, 0.25 * h],
                    Float64[w, h, 0.5 * w, 0.5 * h],
                    Float64[w, h, 0.8 * w, 0.35 * h],
                    Float64[w, h, 0.35 * w, 0.75 * h],
                ]
            elseif inner_name === :Slider && hasproperty(cur, :values) && getproperty(cur, :values) isa AbstractVector
                r = getproperty(cur, :values)
                r_len = length(r)
                if r_len >= 1 && first(r) isa Real
                    r_first = first(r)
                    r_T = eltype(r)
                    r_step = if r isa AbstractRange
                        step(r)
                    elseif r_len == 1
                        zero(r_first)
                    else
                        r[2] - r[1]
                    end
                    if r_step isa Real
                        iv_val = try Bonds.initial_value(cur) catch; missing end
                        idx0 = iv_val === missing ? 1 : something(findfirst(x -> isequal(x, iv_val), r), 1)
                        idxs = unique(Int64[idx0, 1, clamp(r_len ÷ 2, 1, r_len), r_len])
                        # For materialized Vectors, verify exact uniformity across all entries before emitting linear formula.
                        uniform = (r isa AbstractRange) || all(i -> isequal(r[i], convert(r_T, r_first + (i - 1) * r_step)), 1:r_len)
                        ok_lin = uniform && all(idxs) do i
                            tv = try Bonds.transform_value(cur, i) catch; missing end
                            tv !== missing && isequal(tv, convert(r_T, r_first + (i - 1) * r_step))
                        end
                        if ok_lin
                            inner_kind = :slider_range
                            raw_initial = Int64(idx0)
                            raw_samples = Any[i for i in idxs]
                            slider_range = (first=r_first, step=r_step, len=Int64(r_len))
                        end
                    end
                end
            else
                inner_m = try which(Bonds.transform_value, (typeof(cur), Any)) catch; nothing end
                if n_layers > 0 && inner_m === default_m
                    inner_kind = :identity
                    iv = try Bonds.initial_value(cur) catch; missing end
                    if iv !== missing
                        raw_initial = iv
                    end
                    pv = try Bonds.possible_values(cur) catch; nothing end
                    if pv !== nothing && !(pv isa Symbol) && !(nameof(typeof(pv)) in (:InfinitePossibilities, :NotGiven))
                        raw_samples = if pv isa AbstractVector
                            n_pv = length(pv)
                            if n_pv == 0
                                nothing
                            else
                                raw_initial === nothing && (raw_initial = pv[firstindex(pv)])
                                if n_pv <= 5
                                    Any[pv[i] for i in eachindex(pv)]
                                else
                                    Any[pv[i] for i in unique(round.(Int, range(firstindex(pv), lastindex(pv); length=5)))]
                                end
                            end
                        else
                            vals = Any[]
                            for _x in pv
                                push!(vals, _x)
                                length(vals) >= 256 && break
                            end
                            if isempty(vals)
                                nothing
                            else
                                raw_initial === nothing && (raw_initial = vals[1])
                                length(vals) <= 5 ? vals : Any[vals[i] for i in unique(round.(Int, range(1, length(vals); length=5)))]
                            end
                        end
                    end
                end
            end
            (has_custom=true, n_layers=n_layers, inner_kind=inner_kind,
             el_type=string(typeof(el)), raw_initial=raw_initial, raw_samples=raw_samples,
             slider_range=slider_range)
        end))
    catch
        nothing
    end
end

"Build compile-time sandbox preamble expressions that unwrap a bond widget's `TransformedWidget` / `_ImgCoordinatePicker` chain into a pure, Wasm-compilable function `_snap_bond_tf_<n>(raw::RawT)::OutT` without capturing DOM/SVG fields."
function _build_bond_transform_preamble(
    topology,
    n::Symbol,
    info,
    observed_type::DataType,
    import_index;
    notebook_path::AbstractString="",
)
    fn_sym = Symbol("_snap_bond_tf_", n)
    raw_T = typeof(info.raw_initial)
    pre = Expr[]

    # Pure range-backed Slider with no TransformedWidget wrapper needs only literal
    # range parameters — no widget expression lookup required (works inside @htl/md).
    if info.inner_kind === :slider_range && info.n_layers == 0 && info.slider_range !== nothing
        sr = info.slider_range
        r_first = sr.first
        r_step = sr.step
        r_len = sr.len
        push!(pre, :(function $fn_sym(raw::$raw_T)::$observed_type
            local _i = raw < 1 ? Int64(1) : (raw > $r_len ? Int64($r_len) : Int64(raw))
            return convert($observed_type, $r_first + (_i - Int64(1)) * $r_step)
        end))
        return (fn_sym=fn_sym, preamble=pre)
    end

    bcells = PlutoDependencyExplorer.where_assigned(topology, Set([n]))
    isempty(bcells) && return nothing
    bcell = bcells[1]
    bex = _parse_cell(bcell; notebook_path)
    bex === nothing && return nothing
    wexpr = _find_bind_widget_expr(bex, n)
    wexpr === nothing && return nothing

    unresolved = _unresolved_references(topology, bcell)
    direct_providers = Set{Symbol}()
    for entry in import_index
        entry.cell_succeeded && union!(direct_providers, entry.direct_names)
    end
    for entry in import_index
        _import_relevant(entry, unresolved, direct_providers) || continue
        push!(pre, entry.expr)
    end
    for up in _upstream_closure(topology, bcell)
        upex = _parse_cell(up; notebook_path)
        upex === nothing && return nothing
        spre, sbody = _split_preamble(upex, Set([n]))
        append!(pre, spre)
        for s in sbody
            s isa Expr && push!(pre, s)
        end
    end

    el_sym = Symbol("_snap_tf_el_", n)
    chain_sym = Symbol("_snap_tf_chain_", n)
    cc_sym = Symbol("_snap_cc_ctor_", n)

    push!(pre, :(const $el_sym = $wexpr))
    if info.inner_kind === :img_coord_picker
        push!(pre, :(const $cc_sym = let
            _cur = $el_sym
            while nameof(typeof(_cur)) === :TransformedWidget && hasproperty(_cur, :x)
                _cur = getproperty(_cur, :x)
            end
            getfield(parentmodule(typeof(_cur)), :ClickCoordinate)
        end))
    end
    if info.n_layers > 0
        push!(pre, :(const $chain_sym = let
            _tfs = Any[]
            _cur = $el_sym
            while nameof(typeof(_cur)) === :TransformedWidget && hasproperty(_cur, :x) && hasproperty(_cur, :transform)
                push!(_tfs, getproperty(_cur, :transform))
                _cur = getproperty(_cur, :x)
            end
            reverse(_tfs)
        end))
        for k in 1:info.n_layers
            layer_sym = Symbol("_snap_tf_", n, "_", k)
            push!(pre, :(const $layer_sym = $chain_sym[$k]))
        end
    end

    body_stmts = Any[]
    cur_var = :raw
    if info.inner_kind === :img_coord_picker
        push!(body_stmts, :(local _v0 = $cc_sym(raw[1], raw[2], raw[3], raw[4])))
        cur_var = :_v0
    elseif info.inner_kind === :slider_range && info.slider_range !== nothing
        sr = info.slider_range
        r_first = sr.first
        r_step = sr.step
        r_len = sr.len
        push!(body_stmts, :(local _i = raw < 1 ? Int64(1) : (raw > $r_len ? Int64($r_len) : Int64(raw))))
        push!(body_stmts, :(local _v0 = $r_first + (_i - Int64(1)) * $r_step))
        cur_var = :_v0
    end
    for k in 1:info.n_layers
        layer_sym = Symbol("_snap_tf_", n, "_", k)
        next_var = Symbol("_v", k)
        push!(body_stmts, :(local $next_var = $layer_sym($cur_var)))
        cur_var = next_var
    end
    push!(body_stmts, :(return ($cur_var)::$observed_type))
    push!(pre, :(function $fn_sym(raw::$raw_T)::$observed_type
        $(body_stmts...)
    end))
    return (fn_sym=fn_sym, preamble=pre)
end

"""
    extract_groups(session, notebook; connections, original_state) -> Vector{ExtractedGroup}

Extract one island candidate per bond-connection group of `notebook` (which
must be running in `session`, with its initial run complete).
"""
function extract_groups(
    session::ServerSession,
    notebook::Notebook;
    connections::Dict{Symbol,Vector{Symbol}}=bound_variable_connections_graph(session, notebook),
    original_state::Dict=Pluto.notebook_to_js(notebook),
    env_dir::Union{Nothing,String}=nothing,
)::Vector{ExtractedGroup}
    topology = notebook.topology
    groups = sort(_bond_components(connections); by=g -> string(sort(g)))
    inferred_env = env_dir !== nothing ? env_dir :
        notebook.nbpkg_ctx === nothing ? nothing :
        try Pluto.PkgCompat.env_dir(notebook.nbpkg_ctx) catch; nothing end
    import_index = _notebook_import_index(session, notebook, original_state;
        env_dir=inferred_env)

    map(filter(!isempty, groups)) do group
        bond_names = sort(group)

        # Observe types + initial values from the live workspace
        arg_types = DataType[]
        initial_values = Any[]
        reasons = String[]
        synthetic_initials = false
        domains = Any[]
        transforms = Any[]
        bakes = Any[]
        transform_preambles = Expr[]
        for n in bond_names
            fetch_failed = false
            v_synthetic = false   # v holds a RAW client value (not the workspace's transformed one)
            v = try
                Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook), n)
            catch e
                fetch_failed = true   # un-serializable over the workspace boundary
                missing
            end
            bond_domain = nothing
            if v === missing
                # widget without initial_value, run headless — synthesize the
                # initial from the bond's domain (same source precompute trusts)
                domain = try
                    Pluto.possible_bond_values(session, notebook, n)
                catch e
                    Symbol("possible_bond_values failed: $(typeof(e))")
                end
                if domain isa Symbol || isempty(domain)
                    # last resort: read the widget's own rendered html — from the
                    # cell output, else rendered fresh from the workspace's bond
                    # registry (output-suppressed `x = @bind …;` cells have none)
                    wi = _widget_introspect(original_state, topology, n)
                    h = nothing
                    if wi === nothing
                        h = _bond_element_html(session, notebook, n)
                        h === nothing || (wi = _introspect_widget_html(h))
                    end
                    if wi !== nothing
                        v = wi.initial
                        bond_domain = wi.domain
                        synthetic_initials = true
                        v_synthetic = true
                    elseif h !== nothing && occursin("button", lowercase(h))
                        # counter/button widget: custom JS with a `<button>` that
                        # sends a click COUNT (Int, starts 0) — no `<input>` to
                        # introspect. Synthesize a small Int domain; the oracle
                        # verifies it and the compiled body works for any Int the
                        # widget sends at runtime.
                        v = Int64(0)
                        bond_domain = Any[Int64(0), Int64(1), Int64(2)]
                        synthetic_initials = true
                        v_synthetic = true
                    else
                        push!(reasons, "bond $(n) is $(fetch_failed ? "unfetchable" : "missing") and has no usable possible_values ($(domain isa Symbol ? domain : "empty")) or introspectable widget html")
                    end
                else
                    v = first(domain)
                    synthetic_initials = true
                    v_synthetic = true
                end
            end
            # big-int slider values: narrow when exactly representable — the
            # client sends plain ints anyway; the oracle verifies semantics
            if v isa BigInt && typemin(Int64) <= v <= typemax(Int64)
                v = Int64(v)
            end
            # finite-domain transform_value table (Select sends option KEYS;
            # the notebook sees transformed VALUES — tabulate the mapping)
            bond_transform = nothing
            raw_domain = bond_domain
            pv_result = nothing
            if raw_domain === nothing
                pv = try
                    Pluto.possible_bond_values(session, notebook, n)
                catch
                    nothing
                end
                pv_result = pv
                if !(pv isa Symbol || pv === nothing) && !(nameof(typeof(pv)) in (:InfinitePossibilities, :NotGiven))
                    collected = _bounded_collect(pv, 1025)
                    length(collected) <= 1024 && (raw_domain = collected)
                end
            end
            if raw_domain !== nothing && length(raw_domain) <= 1024
                transformed = try
                    Pluto.WorkspaceManager.eval_fetch_in_workspace((session, notebook),
                        :(map(r -> Main.PlutoRunner.transform_bond_value($(QuoteNode(n)), r), $(raw_domain))))
                catch
                    nothing
                end
                if transformed !== nothing && length(transformed) == length(raw_domain) &&
                   any(!isequal(t, r) for (t, r) in zip(transformed, raw_domain))
                    bond_transform = collect(zip(raw_domain, transformed))
                end
                bond_domain = raw_domain
            end
            # a synthetic initial is a RAW client value; the cell fn (and the
            # bridge arg descriptor) work on TRANSFORMED values — remap it
            if bond_transform !== nothing && v_synthetic
                hit = findfirst(p -> isequal(p[1], v), bond_transform)
                hit === nothing || (v = bond_transform[hit][2])
            end
            # BAKE: transformed value not bridge-marshallable, but a finite
            # transform with marshallable keys exists → take the raw KEY as the
            # arg and bake the key⇒value lookup into the fn body. The shim/oracle
            # must then send the raw key (transform=nothing) — wasm does the map.
            bake = nothing
            if !bridge_args_supported(typeof(v)) &&
               bond_transform !== nothing &&
               all(p -> _bakeable(p[2]), bond_transform) &&
               all(p -> bridge_args_supported(typeof(p[1])), bond_transform)
                hit = findfirst(p -> isequal(p[2], v), bond_transform)
                if hit !== nothing
                    bake = bond_transform
                    v = bond_transform[hit][1]   # initial becomes the raw key
                    bond_transform = nothing     # wasm bakes; no client transform
                end
            end
            # INFINITE-DOMAIN / NON-TABULATED TRANSFORM: when finite tabulation
            # did not run (e.g. InfinitePossibilities like ImageCoordinatePicker
            # or >1024-item TransformedWidget), inspect the registered widget so we
            # never silently pass raw JS values into a transformed Julia struct.
            if (raw_domain === nothing || length(raw_domain) > 1024) && bond_transform === nothing && bake === nothing && isempty(reasons)
                ct = _inspect_custom_bond_transform(session, notebook, n)
                if ct !== nothing && ct.has_custom
                    built = (ct.inner_kind in (:img_coord_picker, :slider_range, :identity) &&
                             ct.raw_initial !== nothing &&
                             bridge_args_supported(typeof(ct.raw_initial))) ?
                        _build_bond_transform_preamble(topology, n, ct, typeof(v), import_index; notebook_path=notebook.path) :
                        nothing
                    if built !== nothing
                        bake = (:fn, built.fn_sym)
                        v = ct.raw_initial
                        ct.raw_samples !== nothing && (bond_domain = ct.raw_samples)
                        append!(transform_preambles, built.preamble)
                    else
                        push!(reasons, "bond $(n) has non-identity transform_value ($(ct.el_type)) with infinite/large domain that cannot be compiled to Wasm")
                    end
                end
            end
            # Populate bounded HTML probe domains even when initial v != missing if
            # Pluto.possible_bond_values returned InfinitePossibilities/NotGiven (e.g.
            # NumberField, TextField, combine) so differential_oracle still samples them.
            if bond_domain === nothing && bake === nothing && isempty(reasons) &&
               (pv_result isa Symbol || pv_result === nothing || nameof(typeof(pv_result)) in (:InfinitePossibilities, :NotGiven))
                wi_probe = _widget_introspect(original_state, topology, n)
                if wi_probe === nothing
                    h_probe = _bond_element_html(session, notebook, n)
                    h_probe === nothing || (wi_probe = _introspect_widget_html(h_probe))
                end
                if wi_probe !== nothing && !isempty(wi_probe.domain)
                    compatible = if v isa Union{Tuple,NamedTuple} && wi_probe.initial isa AbstractVector
                        length(wi_probe.initial) == fieldcount(typeof(v))
                    else
                        (wi_probe.initial isa typeof(v)) ||
                            (wi_probe.initial isa Real && v isa Real)
                    end
                    compatible && (bond_domain = wi_probe.domain)
                end
            end
            push!(transforms, bond_transform)
            push!(bakes, bake)
            push!(domains, bond_domain)
            push!(initial_values, v)
            push!(arg_types, typeof(v))
            # the bridge marshals Int/UInt/Float/Bool/Char/String/Tuple/
            # NamedTuple/struct/Vector (nested) — anything outside is honest
            if !bridge_args_supported(typeof(v))
                push!(reasons, "bond $(n) value type $(typeof(v)) is outside the bridge universe")
            end
        end

        plans = CellPlan[]
        preamble = Expr[]
        append!(preamble, transform_preambles)
        if isempty(reasons)
            for cell in _dependent_cells(topology, bond_names)
                plan, pre = _plan_cell(session, notebook, topology, cell, bond_names,
                    arg_types, original_state, bakes, import_index)
                push!(plans, plan)
                append!(preamble, pre)
            end
            unique!(string, preamble)
        end

        ExtractedGroup(;
            bond_names, arg_types, initial_values,
            preamble, cell_plans=plans,
            ok=isempty(reasons), reasons,
            synthetic_initials, domains, transforms,
        )
    end
end
