### A Pluto.jl notebook ###
# v0.20.28

#> [frontmatter]
#> chapter = "1"
#> license_url = "https://github.com/mitmath/computational-thinking/blob/Fall23/LICENSE.md"
#> youtube_id = "Wjcx9sNSLP8"
#> video = "https://www.youtube.com/watch?v=Wjcx9sNSLP8"
#> layout = "layout.jlhtml"
#> description = "Newton's method finds the root of a function by repeatedly following its tangent line. This interactive version runs entirely in your browser as WebAssembly — pick an example function, a starting point, and a number of iterations, and watch the iterates converge."
#> text_license = "CC-BY-SA-4.0"
#> image = "https://user-images.githubusercontent.com/6933510/136196605-b6119b9d-223c-44bc-97d5-ef7cfce66483.gif"
#> code_license = "MIT"
#> section = "6"
#> title = "The Newton Method"
#> tags = ["lecture", "module1", "track_math", "continuous", "differentiation", "root finding", "interactive"]
#> 
#>     [[frontmatter.author]]
#>     name = "MIT mathematics"
#>     url = "https://github.com/mitmath"

using Markdown
using InteractiveUtils

# This Pluto notebook uses @bind for interactivity. When running this notebook outside of Pluto, the following 'mock version' of @bind gives bound variables a default value (instead of an error).
macro bind(def, element)
    #! format: off
    return quote
        local iv = try Base.loaded_modules[Base.PkgId(Base.UUID("6e696c72-6542-2067-7265-42206c756150"), "AbstractPlutoDingetjes")].Bonds.initial_value catch; b -> missing; end
        local el = $(esc(element))
        global $(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : iv(el)
        el
    end
    #! format: on
end

# ╔═╡ f4fda666-7b9c-11eb-0304-716c5e710462
begin
    using PlutoUI, WasmMakie
end

# ╔═╡ d82f1eae-7b9c-11eb-24d8-e1dcb2eef71a
md"""
# The Newton method for finding roots

In science and engineering we constantly need to *solve equations* like $f(x) = 0$.
A point $x^*$ with $f(x^*) = 0$ is called a **root** (or **zero**) of $f$.

The **Newton method** is a classic iterative algorithm that finds such a root by
*following the direction in which the function is pointing*: at the current guess it
builds the **tangent line** and follows it down to the $x$-axis to obtain the next,
hopefully better, guess.

Everything below the sliders runs **in your browser as WebAssembly** — no Julia
server, no install.
"""

# ╔═╡ c924878a-2b6e-55a3-8fa6-341fac30799c
TableOfContents()

# ╔═╡ e410c1d0-7ba1-11eb-394f-71dac89756b7
md"""
## The idea

Suppose we have a guess $x_n$ for the root. The tangent line at $x_n$ has slope
$f'(x_n)$, so it crosses zero at

$$x_{n+1} = x_n - \frac{f(x_n)}{f'(x_n)}.$$

Repeating this gives a *sequence* $x_0, x_1, x_2, \dots$ that converges very quickly
(quadratically) once it is close to a root.

The original lecture used automatic differentiation (`ForwardDiff.jl`) to get
$f'$. WebAssembly can't run that machinery, so here we instead supply **hand-written
analytic derivatives** for a small menu of example functions — the mathematics is
exactly the same.
"""

# ╔═╡ 5ea7344c-7ba2-11eb-2cc5-0bbdca218c82
md"""
## Pick an example function

| choice | ``f(x)`` | ``f'(x)`` | a root |
|:------:|:--------:|:---------:|:------:|
| 1 | ``x^2 - 2`` | ``2x`` | ``\sqrt 2 \approx 1.41421`` |
| 2 | ``x^3 - x`` | ``3x^2 - 1`` | ``0,\ \pm 1`` |
| 3 | ``\cos x - x`` | ``-\sin x - 1`` | ``\approx 0.73909`` |
"""

# ╔═╡ ce44554e-847f-4129-8841-1a729dfa7a2e
md"""
example function = $(@bind which Slider(1:3, show_value=true, default=1))
"""

# ╔═╡ 77ef0cfb-60db-4599-bec2-b65e99e5b246
md"""
starting point x₀ = $(@bind x0 Slider(-3.0:0.1:3.0, show_value=true, default=2.0))
"""

# ╔═╡ 2445da24-7b9d-11eb-02bd-eb99a3d95a2e
md"""
number of iterations n = $(@bind n Slider(0:12, show_value=true, default=5))
"""

# ╔═╡ 6dc89964-7c30-11eb-0a41-8d97b210ed34
"The example function `f(x)` selected by the slider (`which` = 1, 2 or 3)."
function f(x::Float64, which::Int64)
    if which == 1
        return x*x - 2.0
    elseif which == 2
        return x*x*x - x
    else
        return cos(x) - x
    end
end

# ╔═╡ d35e0cc8-7c30-11eb-28d3-17c9e221ea62
"The hand-written analytic derivative `fprime(x)` matching `f`."
function fprime(x::Float64, which::Int64)
    if which == 1
        return 2.0*x
    elseif which == 2
        return 3.0*x*x - 1.0
    else
        return -sin(x) - 1.0
    end
end

# ╔═╡ ba570c4c-7ba2-11eb-2125-9f23e415a1dc
md"""
## The iteration

`newton_sequence` runs the Newton update $x_{n+1} = x_n - f(x_n)/f'(x_n)$ a fixed
number of times and records every iterate, so we can watch it converge.
"""

# ╔═╡ d690f83a-7c2e-11eb-14d7-79a250deb473
"Return the Newton iterates x₀, x₁, …, xₙ for example `which` starting at `x0`."
function newton_sequence(which::Int64, x0::Float64, n::Int64)
    xs = Vector{Float64}(undef, n + 1)
    x = x0
    xs[1] = x
    for i in 1:n
        d = fprime(x, which)
        # guard against a flat tangent (division by zero)
        if d == 0.0
            xs[i + 1] = x
        else
            x = x - f(x, which) / d
            xs[i + 1] = x
        end
    end
    return xs
end

# ╔═╡ 2fb40dc6-7c2f-11eb-2469-8deb4db59b5c
# shown as strings so the Float64 list renders identically in-browser
# (whole-number iterates like 2.0 print as "2.0", matching Julia)
iterates = string.(newton_sequence(which, x0, n))

# ╔═╡ 35791bca-7c2f-11eb-1cfb-8d5ebd0208cb
"The final Newton estimate of the root after `n` iterations."
function newton_root(which::Int64, x0::Float64, n::Int64)
    xs = newton_sequence(which, x0, n)
    return xs[end]
end

# ╔═╡ 2e2e5f0e-7c31-11eb-0da7-770b07ee6202
root_estimate = newton_root(which, x0, n)

# ╔═╡ 1ba1ae44-7ba1-11eb-21ff-558c95446435
md"""
## How well did it converge?

`residual` is $|f(x_n)|$ at the final iterate — it should shrink toward `0` as you
increase the number of iterations `n` (try the slider!).
"""

# ╔═╡ 9addbcbe-7b9e-11eb-3e8c-fbab3be40e05
"The absolute residual |f(x)| at the final Newton iterate."
function residual(which::Int64, x0::Float64, n::Int64)
    x = newton_root(which, x0, n)
    return abs(f(x, which))
end

# ╔═╡ 9bfafcc0-7ba2-11eb-1b67-e3a3803ead08
res = residual(which, x0, n)

# ╔═╡ f153b4b8-7ba0-11eb-37ec-4f1a3dbe20e8
md"""**Final estimate of the root:** $(root_estimate)"""

# ╔═╡ f153b4b8-7ba0-11eb-37ec-4f1a3dbe20e9
md"""**Residual |f(x)| at that estimate:** $(res)

(this shrinks toward 0 as you raise the iteration count `n`)
"""

# ╔═╡ ba570c4c-7ba2-11eb-2125-aaaaaaaaaaaa
md"""
## Visualising the steps

The curve is $f$. The horizontal line is the $x$-axis (where the root lives).
The vertical ticks mark each iterate $x_0, x_1, \dots$ as Newton's method homes in
on the root.
"""

# ╔═╡ f25af026-7b9c-11eb-1f11-77a8b06b2d71
let
    # sample the curve with an integer loop (StepRangeLen iteration is not
    # wasm-compilable yet) over a fixed window
    xs = Float64[]
    ys = Float64[]
    lo = -3.0
    hi = 3.0
    steps = 240
    for k in 0:steps
        t = lo + (hi - lo) * k / steps
        push!(xs, t)
        push!(ys, f(t, which))
    end

    # the Newton iterates (x positions converging on the root)
    seq = newton_sequence(which, x0, n)

    # proven-minimal WasmMakie API (bare Axis + bare lines!, like the known-good
    # figure island): the curve f(x), the x-axis line, and a vertical tick at
    # each Newton iterate so you can watch them home in on the root.
    fig = Figure(size = (480, 320))
    ax = Axis(fig[1, 1])
    lines!(ax, xs, ys)                  # the curve f(x)
    lines!(ax, [lo, hi], [0.0, 0.0])    # the x-axis (where the root lives)
    for v in seq
        lines!(ax, [v, v], [-0.5, 0.5]) # a tick marking this iterate
    end
    fig
end

# ╔═╡ ee91563e-7c3e-11eb-3f65-1f336073869a
md"""
## Appendix

Newton's method converges *quadratically* near a simple root — the number of correct
digits roughly doubles each step — but it can fail if it lands on a point where
$f'(x) = 0$ (a flat tangent), or wander off if it starts far from any root. Try
example `2` ($x^3 - x$) with different starting points to see both fast convergence
and the method jumping between the three roots $0, \pm 1$.
"""

# ╔═╡ 00000000-0000-0000-0000-000000000001
PLUTO_PROJECT_TOML_CONTENTS = """
[deps]
PlutoUI = "7f904dfe-b85e-4ff6-b463-dae2292396a8"
WasmMakie = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"

[compat]
PlutoUI = "~0.7.84"
WasmMakie = "0.2"
"""

# ╔═╡ 00000000-0000-0000-0000-000000000002
PLUTO_MANIFEST_TOML_CONTENTS = """
# This file is machine-generated - editing it directly is not advised

julia_version = "1.12.7"
manifest_format = "2.0"
project_hash = "aac0d40fa64109c267bf5a0444dcfc57e4f1a061"

[[deps.AbstractPlutoDingetjes]]
git-tree-sha1 = "e71ee7b4aa06b045259a7d6101e1cb45ad140bce"
uuid = "6e696c72-6542-2067-7265-42206c756150"
version = "1.4.1"

[[deps.ArgTools]]
uuid = "0dad84c5-d112-42e6-8d28-ef12dabb789f"
version = "1.1.2"

[[deps.Artifacts]]
uuid = "56f22d72-fd6d-98f1-02f0-08ddc0907c33"
version = "1.11.0"

[[deps.Base64]]
uuid = "2a0f44e3-6c83-55bd-87e4-b1978d98bd5f"
version = "1.11.0"

[[deps.Binaryen_jll]]
deps = ["Artifacts", "JLLWrappers", "Libdl"]
git-tree-sha1 = "e249aa8bb57ada48a924e5bb02d141369c691a58"
uuid = "a54ac8ab-712d-5a0e-8e11-9296c0d3c20e"
version = "0.130.0+0"

[[deps.ColorTypes]]
deps = ["FixedPointNumbers", "Random"]
git-tree-sha1 = "af523e59de94de05b9b367a2ca4d63233aacd222"
uuid = "3da002f7-5984-5a60-b8a6-cbb66c0b333f"
version = "0.12.5"
weakdeps = ["StyledStrings"]

    [deps.ColorTypes.extensions]
    StyledStringsExt = "StyledStrings"

[[deps.CompilerSupportLibraries_jll]]
deps = ["Artifacts", "Libdl"]
uuid = "e66e0078-7015-5450-92f7-15fbd957f2ae"
version = "1.3.1+2"

[[deps.Dates]]
deps = ["Printf"]
uuid = "ade2ca70-3891-5945-98fb-dc099432e06a"
version = "1.11.0"

[[deps.Downloads]]
deps = ["ArgTools", "FileWatching", "LibCURL", "NetworkOptions"]
uuid = "f43a241f-c20a-4ad4-852c-f6b1247861c6"
version = "1.7.0"

[[deps.FileWatching]]
uuid = "7b1f6079-737a-58dc-b8bc-7a2ca5c1b5ee"
version = "1.11.0"

[[deps.FixedPointNumbers]]
deps = ["Random", "Statistics"]
git-tree-sha1 = "59af96b98217c6ef4ae0dfe065ac7c20831d1a84"
uuid = "53c48c17-4a7d-5ca2-90c5-79b7896eea93"
version = "0.8.6"

[[deps.Hyperscript]]
deps = ["Test"]
git-tree-sha1 = "179267cfa5e712760cd43dcae385d7ea90cc25a4"
uuid = "47d2ed2b-36de-50cf-bf87-49c2cf4b8b91"
version = "0.0.5"

[[deps.HypertextLiteral]]
deps = ["Tricks"]
git-tree-sha1 = "d1a86724f81bcd184a38fd284ce183ec067d71a0"
uuid = "ac1192a8-f4b3-4bfe-ba22-af5b92cd3ab2"
version = "1.0.0"

[[deps.IOCapture]]
deps = ["Logging", "Random"]
git-tree-sha1 = "0ee181ec08df7d7c911901ea38baf16f755114dc"
uuid = "b5f81e59-6552-4d32-b1f0-c071b021bf89"
version = "1.0.0"

[[deps.InteractiveUtils]]
deps = ["Markdown"]
uuid = "b77e0a4c-d291-57a0-90e8-8db25a27a240"
version = "1.11.0"

[[deps.JLLWrappers]]
deps = ["Artifacts", "Preferences"]
git-tree-sha1 = "7204148362dafe5fe6a273f855b8ccbe4df8173e"
uuid = "692b3bcd-3c85-4b1f-b108-f13ce0eb3210"
version = "1.8.0"

[[deps.JuliaSyntaxHighlighting]]
deps = ["StyledStrings"]
uuid = "ac6e5ff7-fb65-4e79-a425-ec3bc9c03011"
version = "1.12.0"

[[deps.LibCURL]]
deps = ["LibCURL_jll", "MozillaCACerts_jll"]
uuid = "b27032c2-a3e7-50c8-80cd-2d36dbcbfd21"
version = "0.6.4"

[[deps.LibCURL_jll]]
deps = ["Artifacts", "LibSSH2_jll", "Libdl", "OpenSSL_jll", "Zlib_jll", "nghttp2_jll"]
uuid = "deac9b47-8bc7-5906-a0fe-35ac56dc84c0"
version = "8.15.0+0"

[[deps.LibSSH2_jll]]
deps = ["Artifacts", "Libdl", "OpenSSL_jll"]
uuid = "29816b5a-b9ab-546f-933c-edad1886dfa8"
version = "1.11.3+1"

[[deps.Libdl]]
uuid = "8f399da3-3557-5675-b5ff-fb832c97cbdb"
version = "1.11.0"

[[deps.LinearAlgebra]]
deps = ["Libdl", "OpenBLAS_jll", "libblastrampoline_jll"]
uuid = "37e2e46d-f89d-539d-b4ee-838fcccc9c8e"
version = "1.12.0"

[[deps.Logging]]
uuid = "56ddb016-857b-54e1-b83d-db4d58db5568"
version = "1.11.0"

[[deps.MIMEs]]
git-tree-sha1 = "c64d943587f7187e751162b3b84445bbbd79f691"
uuid = "6c6e2e6c-3030-632d-7369-2d6c69616d65"
version = "1.1.0"

[[deps.Markdown]]
deps = ["Base64", "JuliaSyntaxHighlighting", "StyledStrings"]
uuid = "d6f4376e-aef5-505a-96c1-9c027394607a"
version = "1.11.0"

[[deps.MozillaCACerts_jll]]
uuid = "14a3606d-f60d-562e-9121-12d972cd8159"
version = "2025.11.4"

[[deps.NetworkOptions]]
uuid = "ca575930-c2e3-43a9-ace4-1e988b2c1908"
version = "1.3.0"

[[deps.OpenBLAS_jll]]
deps = ["Artifacts", "CompilerSupportLibraries_jll", "Libdl"]
uuid = "4536629a-c528-5b80-bd46-f80d51c5b363"
version = "0.3.29+0"

[[deps.OpenSSL_jll]]
deps = ["Artifacts", "Libdl"]
uuid = "458c3c95-2e84-50aa-8efc-19380b2a3a95"
version = "3.5.6+0"

[[deps.PlutoUI]]
deps = ["AbstractPlutoDingetjes", "Base64", "ColorTypes", "Dates", "Downloads", "FixedPointNumbers", "Hyperscript", "HypertextLiteral", "IOCapture", "InteractiveUtils", "Logging", "MIMEs", "Markdown", "Random", "Reexport", "URIs", "UUIDs"]
git-tree-sha1 = "9869376035f47756b8b8e711fd0d06a06d51da6f"
uuid = "7f904dfe-b85e-4ff6-b463-dae2292396a8"
version = "0.7.84"

[[deps.Preferences]]
deps = ["TOML"]
git-tree-sha1 = "aef1987d90dcc2e2cbd919ad10b2d25bcce4f418"
uuid = "21216c6a-2e73-6563-6e65-726566657250"
version = "1.6.1"

[[deps.Printf]]
deps = ["Unicode"]
uuid = "de0858da-6303-5e67-8744-51eddeeeb8d7"
version = "1.11.0"

[[deps.Random]]
deps = ["SHA"]
uuid = "9a3f8284-a2c9-5f02-9a11-845980a1fd5c"
version = "1.11.0"

[[deps.Reexport]]
git-tree-sha1 = "45e428421666073eab6f2da5c9d310d99bb12f9b"
uuid = "189a3867-3050-52da-a836-e630ba90ab69"
version = "1.2.2"

[[deps.SHA]]
uuid = "ea8e919c-243c-51af-8825-aaa63cd721ce"
version = "0.7.0"

[[deps.Serialization]]
uuid = "9e88b42a-f829-5b0c-bbe9-9e923198166b"
version = "1.11.0"

[[deps.Statistics]]
deps = ["LinearAlgebra"]
git-tree-sha1 = "e2b53ce13a53367e96601081e33d34746b571bad"
uuid = "10745b16-79ce-11e8-11f9-7d13ad32a3b2"
version = "1.11.5"

    [deps.Statistics.extensions]
    SparseArraysExt = ["SparseArrays"]

    [deps.Statistics.weakdeps]
    SparseArrays = "2f01184e-e22b-5df5-ae63-d93ebab69eaf"

[[deps.StyledStrings]]
uuid = "f489334b-da3d-4c2e-b8f0-e476e12c162b"
version = "1.11.0"

[[deps.TOML]]
deps = ["Dates"]
uuid = "fa267f1f-6049-4f14-aa54-33bafae1ed76"
version = "1.0.3"

[[deps.Test]]
deps = ["InteractiveUtils", "Logging", "Random", "Serialization"]
uuid = "8dfed614-e22c-5e08-85e1-65c5234f0b40"
version = "1.11.0"

[[deps.Tricks]]
git-tree-sha1 = "311349fd1c93a31f783f977a71e8b062a57d4101"
uuid = "410a4b4d-49e4-4fbc-ab6d-cb71b17b3775"
version = "0.1.13"

[[deps.URIs]]
deps = ["Serialization"]
git-tree-sha1 = "eb3b85ca904a1d1647b15acc091b113b8874b648"
uuid = "5c2747f8-b7ea-4ff2-ba2e-563bfd36b1d4"
version = "1.7.3"

[[deps.UUIDs]]
deps = ["Random", "SHA"]
uuid = "cf7118a7-6976-5b1a-9a39-7adc72f591a4"
version = "1.11.0"

[[deps.Unicode]]
uuid = "4ec0a83e-493e-50e2-b9ac-8f72acf5a8f5"
version = "1.11.0"

[[deps.WasmMakie]]
deps = ["Base64", "WasmTarget"]
git-tree-sha1 = "945ed36672dcc08577f1f15f7426acb7732a89c9"
uuid = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"
version = "0.2.2"

[[deps.WasmTarget]]
deps = ["Binaryen_jll", "LinearAlgebra", "Random"]
git-tree-sha1 = "5eb8550377140de6cd1f3167a56ceba1fb4f28c0"
uuid = "9f3a1415-1112-405b-ae89-c61daf9872bd"
version = "0.7.0"

[[deps.Zlib_jll]]
deps = ["Libdl"]
uuid = "83775a58-1f1d-513f-b197-d71354ab007a"
version = "1.3.1+2"

[[deps.libblastrampoline_jll]]
deps = ["Artifacts", "Libdl"]
uuid = "8e850b90-86db-534c-a0d3-1478176c7d93"
version = "5.15.0+0"

[[deps.nghttp2_jll]]
deps = ["Artifacts", "Libdl"]
uuid = "8e850ede-7688-5339-a07c-302acd2aaf8d"
version = "1.64.0+1"
"""

# ╔═╡ Cell order:
# ╟─d82f1eae-7b9c-11eb-24d8-e1dcb2eef71a
# ╟─c924878a-2b6e-55a3-8fa6-341fac30799c
# ╠═f4fda666-7b9c-11eb-0304-716c5e710462
# ╟─e410c1d0-7ba1-11eb-394f-71dac89756b7
# ╟─5ea7344c-7ba2-11eb-2cc5-0bbdca218c82
# ╟─ce44554e-847f-4129-8841-1a729dfa7a2e
# ╟─77ef0cfb-60db-4599-bec2-b65e99e5b246
# ╟─2445da24-7b9d-11eb-02bd-eb99a3d95a2e
# ╠═6dc89964-7c30-11eb-0a41-8d97b210ed34
# ╠═d35e0cc8-7c30-11eb-28d3-17c9e221ea62
# ╟─ba570c4c-7ba2-11eb-2125-9f23e415a1dc
# ╠═d690f83a-7c2e-11eb-14d7-79a250deb473
# ╠═2fb40dc6-7c2f-11eb-2469-8deb4db59b5c
# ╠═35791bca-7c2f-11eb-1cfb-8d5ebd0208cb
# ╠═2e2e5f0e-7c31-11eb-0da7-770b07ee6202
# ╟─1ba1ae44-7ba1-11eb-21ff-558c95446435
# ╠═9addbcbe-7b9e-11eb-3e8c-fbab3be40e05
# ╠═9bfafcc0-7ba2-11eb-1b67-e3a3803ead08
# ╟─f153b4b8-7ba0-11eb-37ec-4f1a3dbe20e8
# ╟─f153b4b8-7ba0-11eb-37ec-4f1a3dbe20e9
# ╟─ba570c4c-7ba2-11eb-2125-aaaaaaaaaaaa
# ╠═f25af026-7b9c-11eb-1f11-77a8b06b2d71
# ╟─ee91563e-7c3e-11eb-3f65-1f336073869a
# ╟─00000000-0000-0000-0000-000000000001
# ╟─00000000-0000-0000-0000-000000000002
