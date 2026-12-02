# bridge.jl — Self-contained, WasmTarget-v0.7-native value bridge (cursor-tape ABI).
#
# Replaces the removed WasmTarget v0.5 `WasmTarget.Bridge` internal module and
# the slow `_str_len` / `_str_byte` byte loops with a tiny, standard-Julia
# `"snapshot_io"` host import module:
#
#   JS -> Wasm (input tape):
#     in_i64() -> Int64          (Bool, Integer, Char codepoint, Float64/Float32 bits)
#     in_str() -> WasmExternRef  (JS string -> Julia String via WasmTarget.from_js_string)
#     in_len() -> Int64          (Vector length)
#
#   Wasm -> JS (output tape):
#     out_i64(v::Int64)          (Bool, Integer, Char codepoint, Float64/Float32 bits)
#     out_str(s::WasmExternRef)  (Julia String -> JS string via WasmTarget.to_js_string)
#     out_len(n::Int64)          (Vector length)
#
# Because every value crosses via typed scalar / `wasm:js-string` host calls
# inside pure Julia generated decoders/encoders:
#   - Zero WasmGC internal struct/array constructors are exported across the boundary.
#   - Every `@ccallable` cell function has uniform signature `() -> Int64`.
#   - Arbitrary concrete types (scalars, String, Char, Vector{T}, nested Vectors,
#     Tuple, NamedTuple, Dates.DateTime, concrete structs) work seamlessly across
#     WasmTarget v0.6, v0.7, and future Wasm Component Model / WIT upgrades.

import WasmTarget
import Dates

const SNAPSHOT_IO_MODULE = "snapshot_io"

# ── Typed host-import stubs ("snapshot_io") ──────────────────────────────────

@noinline _snap_in_i64()::Int64 =
    ccall((:in_i64, "snapshot_io"), Int64, ())

@noinline _snap_in_str()::WasmTarget.WasmExternRef =
    ccall((:in_str, "snapshot_io"), WasmTarget.WasmExternRef, ())

@noinline _snap_in_len()::Int64 =
    ccall((:in_len, "snapshot_io"), Int64, ())

@noinline _snap_out_i64(v::Int64)::Nothing =
    ccall((:out_i64, "snapshot_io"), Cvoid, (Int64,), v)

@noinline _snap_out_str(s::WasmTarget.WasmExternRef)::Nothing =
    ccall((:out_str, "snapshot_io"), Cvoid, (WasmTarget.WasmExternRef,), s)

@noinline _snap_out_len(n::Int64)::Nothing =
    ccall((:out_len, "snapshot_io"), Cvoid, (Int64,), n)

# ── Type support & JSON descriptors ──────────────────────────────────────────

const _BRIDGE_INT_TYPES = Union{
    Bool, Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64,
}
const _BRIDGE_FLOAT_TYPES = Union{Float32, Float64}

"""
    bridge_type_supported(T) -> Bool

Return `true` when values of concrete type `T` can cross the Snapshot tape
boundary (either as a bond input or as a tree-rendered output).
"""
function bridge_type_supported(T)::Bool
    T isa DataType && isconcretetype(T) || return false
    T === Bool && return true
    T <: _BRIDGE_INT_TYPES && return true
    T <: _BRIDGE_FLOAT_TYPES && return true
    T === Char && return true
    T === String && return true
    if T <: Vector || T <: Matrix
        return bridge_type_supported(eltype(T))
    end
    if T <: Tuple || T <: NamedTuple || (isstructtype(T) && !ismutabletype(T))
        return all(bridge_type_supported(fieldtype(T, i)) for i in 1:fieldcount(T))
    end
    return false
end

const bridge_args_supported = bridge_type_supported

"""
    bridge_descriptor(T::DataType) -> Union{Dict{String,Any},Nothing}

Build the compact JSON descriptor for type `T`, shared identically between
Julia export-time verification, the differential oracle, `islands.json`, and
the browser `shim.js` / `tree_body.js`.
"""
function bridge_descriptor(T)::Union{Dict{String,Any},Nothing}
    bridge_type_supported(T) || return nothing
    if T === Bool
        return Dict{String,Any}("k" => "int", "w" => 1)
    elseif T <: _BRIDGE_INT_TYPES
        return Dict{String,Any}("k" => "int", "w" => sizeof(T) * 8, "signed" => (T <: Signed))
    elseif T === Float64
        return Dict{String,Any}("k" => "bits", "w" => 64)
    elseif T === Float32
        return Dict{String,Any}("k" => "bits", "w" => 32)
    elseif T === Char
        return Dict{String,Any}("k" => "char")
    elseif T === String
        return Dict{String,Any}("k" => "str")
    elseif T <: Vector
        el = bridge_descriptor(eltype(T))
        el === nothing && return nothing
        return Dict{String,Any}("k" => "vec", "el" => el)
    elseif T <: Matrix
        el = bridge_descriptor(eltype(T))
        el === nothing && return nothing
        return Dict{String,Any}("k" => "mat", "el" => el)
    elseif T <: Tuple || T <: NamedTuple || (isstructtype(T) && !ismutabletype(T))
        fs = Any[]
        for i in 1:fieldcount(T)
            fd = bridge_descriptor(fieldtype(T, i))
            fd === nothing && return nothing
            push!(fs, Dict{String,Any}("d" => fd))
        end
        d = Dict{String,Any}("k" => "fields", "fs" => fs)
        if !(T <: Tuple)
            d["names"] = String[string(fn) for fn in fieldnames(T)]
        end
        return d
    end
    return nothing
end

# ── Julia value -> tagged JSON tree (export-time verify & oracle) ────────────

function bridge_value_to_tree(d::AbstractDict, v)
    k = d["k"]
    if k == "int"
        if v isa Bool
            return Dict{String,Any}("x" => v ? "1" : "0")
        elseif v isa Unsigned
            return Dict{String,Any}("x" => string(reinterpret(Int64, UInt64(v))))
        else
            return Dict{String,Any}("x" => string(Int64(v)))
        end
    elseif k == "bits"
        w = Int(get(d, "w", 64))
        if w == 64
            return Dict{String,Any}("x" => string(reinterpret(Int64, Float64(v))))
        else
            return Dict{String,Any}("x" => string(Int64(reinterpret(UInt32, Float32(v)))))
        end
    elseif k == "char"
        return Dict{String,Any}("x" => string(Int64(UInt32(Char(v)))))
    elseif k == "str"
        return Dict{String,Any}("s" => String(v))
    elseif k == "vec"
        el = d["el"]
        return Dict{String,Any}("a" => Any[bridge_value_to_tree(el, x) for x in v])
    elseif k == "mat"
        el = d["el"]
        nr, nc = size(v, 1), size(v, 2)
        return Dict{String,Any}(
            "r" => nr,
            "c" => nc,
            "a" => Any[bridge_value_to_tree(el, v[i, j]) for i in 1:nr for j in 1:nc],
        )
    elseif k == "fields"
        fs = d["fs"]
        vals = if v isa Tuple || v isa AbstractVector
            Any[bridge_value_to_tree(fs[i]["d"], v[i]) for i in eachindex(fs)]
        else
            Any[bridge_value_to_tree(fs[i]["d"], getfield(v, i)) for i in eachindex(fs)]
        end
        return Dict{String,Any}("f" => vals)
    end
    error("unsupported bridge descriptor kind: $(k)")
end

# ── Pure-Julia Wasm-side decoder & encoder codegen ───────────────────────────

"""
    emit_bridge_decode_expr(T::DataType) -> Expr

Generate a type-stable, trim-clean Julia expression that reads a value of type
`T` from the `"snapshot_io"` input tape.
"""
function emit_bridge_decode_expr(T::DataType)
    if T === Bool
        return :($(_snap_in_i64)() != Int64(0))
    elseif T === Int64
        return :($(_snap_in_i64)())
    elseif T === UInt64
        return :(Base.reinterpret(UInt64, $(_snap_in_i64)()))
    elseif T <: _BRIDGE_INT_TYPES
        return :($(T)($(_snap_in_i64)()))
    elseif T === Float64
        return :(Base.reinterpret(Float64, $(_snap_in_i64)()))
    elseif T === Float32
        return :(Base.reinterpret(Float32, Base.unsafe_trunc(UInt32, $(_snap_in_i64)())))
    elseif T === Char
        return :(Base.Char(Base.unsafe_trunc(UInt32, $(_snap_in_i64)())))
    elseif T === String
        return :($(WasmTarget.from_js_string)($(_snap_in_str)()))
    elseif T <: Vector
        E = eltype(T)
        n_sym = gensym(:n)
        v_sym = gensym(:v)
        i_sym = gensym(:i)
        el_ex = emit_bridge_decode_expr(E)
        return quote
            local $n_sym = Int($(_snap_in_len)())
            local $v_sym = Vector{$E}(undef, $n_sym)
            for $i_sym in 1:$n_sym
                @inbounds $v_sym[$i_sym] = $el_ex
            end
            $v_sym
        end
    elseif T <: Matrix
        E = eltype(T)
        nr_sym = gensym(:nr)
        nc_sym = gensym(:nc)
        m_sym = gensym(:m)
        r_sym = gensym(:r)
        c_sym = gensym(:c)
        el_ex = emit_bridge_decode_expr(E)
        return quote
            local $nr_sym = Int($(_snap_in_len)())
            local $nc_sym = Int($(_snap_in_len)())
            local $m_sym = Matrix{$E}(undef, $nr_sym, $nc_sym)
            for $r_sym in 1:$nr_sym
                for $c_sym in 1:$nc_sym
                    @inbounds $m_sym[$r_sym, $c_sym] = $el_ex
                end
            end
            $m_sym
        end
    elseif T <: Tuple
        args = [emit_bridge_decode_expr(fieldtype(T, i)) for i in 1:fieldcount(T)]
        return Expr(:tuple, args...)
    elseif T <: NamedTuple
        args = [emit_bridge_decode_expr(fieldtype(T, i)) for i in 1:fieldcount(T)]
        return :($T($(Expr(:tuple, args...))))
    elseif isstructtype(T) && !ismutabletype(T)
        args = [emit_bridge_decode_expr(fieldtype(T, i)) for i in 1:fieldcount(T)]
        return Expr(:call, T, args...)
    end
    error("cannot emit bridge decoder for unsupported type $(T)")
end

"""
    emit_bridge_encode_expr(T::DataType, val_expr) -> Expr

Generate a type-stable, trim-clean Julia expression that writes `val_expr::T`
to the `"snapshot_io"` output tape.
"""
function emit_bridge_encode_expr(T::DataType, val_expr)
    if T === Bool
        return :($(_snap_out_i64)($val_expr ? Int64(1) : Int64(0)))
    elseif T === Int64
        return :($(_snap_out_i64)($val_expr))
    elseif T === UInt64
        return :($(_snap_out_i64)(Base.reinterpret(Int64, $val_expr)))
    elseif T <: _BRIDGE_INT_TYPES
        return :($(_snap_out_i64)(Int64($val_expr)))
    elseif T === Float64
        return :($(_snap_out_i64)(Base.reinterpret(Int64, $val_expr)))
    elseif T === Float32
        return :($(_snap_out_i64)(Int64(Base.reinterpret(UInt32, $val_expr))))
    elseif T === Char
        return :($(_snap_out_i64)(Int64(UInt32($val_expr))))
    elseif T === String
        return :($(_snap_out_str)($(WasmTarget.to_js_string)($val_expr)))
    elseif T <: Vector
        E = eltype(T)
        v_sym = gensym(:v)
        n_sym = gensym(:n)
        i_sym = gensym(:i)
        el_ex = emit_bridge_encode_expr(E, :(@inbounds $v_sym[$i_sym]))
        return quote
            local $v_sym = $val_expr
            local $n_sym = length($v_sym)
            $(_snap_out_len)(Int64($n_sym))
            for $i_sym in 1:$n_sym
                $el_ex
            end
            nothing
        end
    elseif T <: Matrix
        E = eltype(T)
        m_sym = gensym(:m)
        nr_sym = gensym(:nr)
        nc_sym = gensym(:nc)
        r_sym = gensym(:r)
        c_sym = gensym(:c)
        el_ex = emit_bridge_encode_expr(E, :(@inbounds $m_sym[$r_sym, $c_sym]))
        return quote
            local $m_sym = $val_expr
            local $nr_sym = size($m_sym, 1)
            local $nc_sym = size($m_sym, 2)
            $(_snap_out_len)(Int64($nr_sym))
            $(_snap_out_len)(Int64($nc_sym))
            for $r_sym in 1:$nr_sym
                for $c_sym in 1:$nc_sym
                    $el_ex
                end
            end
            nothing
        end
    elseif T <: Tuple || T <: NamedTuple || (isstructtype(T) && !ismutabletype(T))
        v_sym = gensym(:s)
        stmts = Any[:(local $v_sym = $val_expr)]
        for i in 1:fieldcount(T)
            push!(stmts, emit_bridge_encode_expr(fieldtype(T, i), :(Core.getfield($v_sym, $i))))
        end
        push!(stmts, :nothing)
        return Expr(:block, stmts...)
    end
    error("cannot emit bridge encoder for unsupported type $(T)")
end

# ── Shared JS runtime for the cursor-tape ABI (Node verifier, oracle, shim) ──

const BRIDGE_TAPE_JS = raw"""
const createSnapshotTape = () => {
  const inI = [], inS = [], inL = [];
  let pI = 0, pS = 0, pL = 0;
  const outI = [], outS = [], outL = [];
  let qI = 0, qS = 0, qL = 0;
  const _td = new TextDecoder();
  const reset = () => {
    inI.length = 0; inS.length = 0; inL.length = 0;
    pI = 0; pS = 0; pL = 0;
    outI.length = 0; outS.length = 0; outL.length = 0;
    qI = 0; qS = 0; qL = 0;
  };
  const pushTree = (d, t) => {
    switch (d.k) {
      case "int":
      case "bits":
      case "char":
        inI.push(BigInt(t.x));
        return;
      case "str":
        inS.push(typeof t.s === "string" ? t.s : _td.decode(Uint8Array.from(t.s)));
        return;
      case "vec":
        inL.push(BigInt(t.a.length));
        for (let i = 0; i < t.a.length; i++) pushTree(d.el, t.a[i]);
        return;
      case "mat":
        inL.push(BigInt(t.r));
        inL.push(BigInt(t.c));
        for (let i = 0; i < t.a.length; i++) pushTree(d.el, t.a[i]);
        return;
      case "fields":
        for (let i = 0; i < d.fs.length; i++) pushTree(d.fs[i].d, t.f[i]);
        return;
      default:
        throw new Error("bad bridge desc kind " + d.k);
    }
  };
  const readTree = (d) => {
    switch (d.k) {
      case "int":
      case "bits":
      case "char":
        return { x: String(outI[qI++]) };
      case "str":
        return { s: outS[qS++] };
      case "vec": {
        const n = Number(outL[qL++]);
        const a = new Array(n);
        for (let i = 0; i < n; i++) a[i] = readTree(d.el);
        return { a };
      }
      case "mat": {
        const r = Number(outL[qL++]);
        const c = Number(outL[qL++]);
        const a = new Array(r * c);
        for (let i = 0; i < r * c; i++) a[i] = readTree(d.el);
        return { r, c, a };
      }
      case "fields": {
        const f = new Array(d.fs.length);
        for (let i = 0; i < d.fs.length; i++) f[i] = readTree(d.fs[i].d);
        return { f };
      }
      default:
        throw new Error("bad bridge desc kind " + d.k);
    }
  };
  const readString = () => (qS < outS.length ? outS[qS++] : "");
  const imports = {
    in_i64: () => inI[pI++],
    in_str: () => inS[pS++],
    in_len: () => inL[pL++],
    out_i64: (v) => { outI.push(v); },
    out_str: (s) => { outS.push(s); },
    out_len: (n) => { outL.push(n); },
  };
  return { reset, pushTree, readTree, readString, imports };
};
"""
