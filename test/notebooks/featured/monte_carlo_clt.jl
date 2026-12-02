### A Pluto.jl notebook ###
# v0.20.28

#> [frontmatter]
#> order = "02"
#> title = "Monte Carlo & Central Limit Lab"
#> tags = ["statistics", "random", "monte-carlo", "wasm"]
#> description = "Run thousands of Julia Random.Xoshiro Monte Carlo trials live in WebAssembly and watch sample means converge to the Gaussian Central Limit Theorem curve."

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

# ╔═╡ c2000001-0000-4000-8000-000000000001
using PlutoUI

# ╔═╡ c2000002-0000-4000-8000-000000000002
md"""
# Monte Carlo & Central Limit Lab

Take $n$ independent draws from almost any distribution with mean $\mu$ and variance $\sigma^2$. As $n$ grows, the distribution of their sample mean $\bar{X}_n$ converges to a normal curve $\mathcal{N}(\mu, \sigma^2 / n)$, even when the underlying distribution is skewed or bimodal.

Every simulation below runs real Julia `Random.Xoshiro` and `Statistics` code compiled to **WasmGC** by `WasmTarget.jl`. Drag the sliders to change the source distribution, sample size $n$, trial count $M$, or RNG seed.
"""

# ╔═╡ c2000010-0000-4000-8000-000000000010
import Random

# ╔═╡ c2000011-0000-4000-8000-000000000011
import Statistics

# ╔═╡ c2000003-0000-4000-8000-000000000003
md"""
**Source distribution** (`1` = Uniform, `2` = Exponential, `3` = Bimodal) = $(@bind dist_kind Slider(1:3, default = 2, show_value = true))
"""

# ╔═╡ c2000004-0000-4000-8000-000000000004
md"""
**Sample size per draw** $n$ = $(@bind sample_n Slider(1:30, default = 8, show_value = true))
"""

# ╔═╡ c2000005-0000-4000-8000-000000000005
md"""
**Monte Carlo trials** $M$ = $(@bind n_trials Slider(200:200:3000, default = 1200, show_value = true))
"""

# ╔═╡ c2000006-0000-4000-8000-000000000006
md"""
**RNG seed** = $(@bind seed Slider(1:25, default = 7, show_value = true))
"""

# ╔═╡ c2000012-0000-4000-8000-000000000012
function draw_one(rng::Random.Xoshiro, kind::Int)::Float64
    u = Random.rand(rng)
    if kind == 1
        return 2.0 * u
    elseif kind == 2
        return -log(max(1e-12, 1.0 - u))
    else
        u2 = Random.rand(rng)
        base = u < 0.5 ? 0.35 : 1.65
        return base + 0.18 * (u2 - 0.5)
    end
end

# ╔═╡ c2000013-0000-4000-8000-000000000013
function dist_sigma(kind::Int)::Float64
    if kind == 1
        return sqrt(1.0 / 3.0)
    elseif kind == 2
        return 1.0
    else
        return sqrt(0.4225 + 0.0027)
    end
end

# ╔═╡ c2000014-0000-4000-8000-000000000014
function dist_label(kind::Int)::String
    if kind == 1
        return "Uniform(0, 2)"
    elseif kind == 2
        return "Exponential(1)"
    else
        return "Bimodal mixture"
    end
end

# ╔═╡ c2000015-0000-4000-8000-000000000015
function fmt3(x::Float64)::String
    neg = x < 0.0
    scaled = round(Int, abs(x) * 1000.0)
    whole = div(scaled, 1000)
    frac = mod(scaled, 1000)
    fstr = frac < 10 ? string("00", frac) : (frac < 100 ? string("0", frac) : string(frac))
    return neg ? string("-", whole, ".", fstr) : string(whole, ".", fstr)
end

# ╔═╡ c2000016-0000-4000-8000-000000000016
function fmt1(x::Float64)::String
    neg = x < 0.0
    scaled = round(Int, abs(x) * 10.0)
    whole = div(scaled, 10)
    frac = mod(scaled, 10)
    return neg ? string("-", whole, ".", frac) : string(whole, ".", frac)
end

# ╔═╡ c2000017-0000-4000-8000-000000000017
function run_clt(kind::Int, n::Int, trials::Int, seed::Int)::Vector{Float64}
    rng = Random.Xoshiro(UInt64(seed * 9973 + 17))
    means = Vector{Float64}(undef, trials)
    inv_n = 1.0 / Float64(n)
    for t in 1:trials
        s = 0.0
        for _ in 1:n
            s += draw_one(rng, kind)
        end
        means[t] = s * inv_n
    end
    return means
end

# ╔═╡ c2000018-0000-4000-8000-000000000018
function render_clt_svg(kind::Int, n::Int, trials::Int, seed::Int)
    means = run_clt(kind, n, trials, seed)
    emp_mu = Statistics.mean(means)
    emp_sd = Statistics.std(means)
    mu0 = 1.0
    sigma0 = dist_sigma(kind)
    label = dist_label(kind)
    theo_sd = sigma0 / sqrt(Float64(n))

    lo = 0.0
    hi = 2.4
    nbins = 28
    bw = (hi - lo) / Float64(nbins)
    counts = zeros(Int, nbins)
    for m in means
        idx = floor(Int, (m - lo) / bw) + 1
        if 1 <= idx <= nbins
            counts[idx] += 1
        end
    end

    densities = Vector{Float64}(undef, nbins)
    max_d = 0.25
    for i in 1:nbins
        d = Float64(counts[i]) / (Float64(trials) * bw)
        densities[i] = d
        if d > max_d
            max_d = d
        end
    end
    sqrt2pi = 2.5066282746310002
    peak_gauss = 1.0 / (theo_sd * sqrt2pi)
    if peak_gauss > max_d
        max_d = peak_gauss
    end
    max_d *= 1.12

    w = 640.0
    h = 260.0
    pl = 46.0
    pr = 20.0
    pt = 36.0
    pb = 34.0
    pw = w - pl - pr
    ph = h - pt - pb

    parts = String[]
    push!(parts, "<div style=\"width:100%;max-width:660px;margin:0 auto;\">")
    push!(parts, "<svg viewBox=\"0 0 640 260\" width=\"100%\" style=\"display:block;border-radius:12px;border:1px solid color-mix(in oklab,var(--color-base-content) 14%,transparent);background:var(--color-base-100);\">")
    push!(parts, string("<text x=\"46\" y=\"22\" font-size=\"12\" font-weight=\"600\" fill=\"var(--color-base-content)\" opacity=\"0.8\">", label, " sample means (n=", string(n), ", M=", string(trials), ")</text>"))
    push!(parts, "<line x1=\"465\" y1=\"18\" x2=\"485\" y2=\"18\" stroke=\"var(--color-secondary)\" stroke-width=\"2.5\"/>")
    push!(parts, "<text x=\"491\" y=\"22\" font-size=\"11\" fill=\"var(--color-base-content)\" opacity=\"0.7\">CLT Normal curve</text>")

    for k in 0:3
        gy = pt + ph * (Float64(k) / 3.0)
        push!(parts, string("<line x1=\"", fmt1(pl), "\" y1=\"", fmt1(gy), "\" x2=\"", fmt1(w - pr), "\" y2=\"", fmt1(gy), "\" stroke=\"var(--color-base-content)\" stroke-opacity=\"0.1\" stroke-width=\"1\"/>"))
    end

    bar_w = pw / Float64(nbins)
    for i in 1:nbins
        bx = pl + Float64(i - 1) * bar_w + 1.0
        bh = (densities[i] / max_d) * ph
        by = pt + ph - bh
        push!(parts, string("<rect x=\"", fmt1(bx), "\" y=\"", fmt1(by), "\" width=\"", fmt1(max(1.0, bar_w - 2.0)), "\" height=\"", fmt1(max(0.0, bh)), "\" rx=\"2\" fill=\"color-mix(in oklab,var(--color-primary) 62%,transparent)\" stroke=\"var(--color-primary)\" stroke-width=\"0.8\"/>"))
    end

    push!(parts, "<polyline fill=\"none\" stroke=\"var(--color-secondary)\" stroke-width=\"2.6\" stroke-linecap=\"round\" points=\"")
    npts = 80
    for i in 0:npts
        xv = lo + (hi - lo) * (Float64(i) / Float64(npts))
        z = (xv - mu0) / theo_sd
        gv = exp(-0.5 * z * z) / (theo_sd * sqrt2pi)
        if i > 0
            push!(parts, " ")
        end
        px = pl + ((xv - lo) / (hi - lo)) * pw
        py = pt + ph - (gv / max_d) * ph
        push!(parts, string(fmt1(px), ",", fmt1(py)))
    end
    push!(parts, "\"/>")

    mx = pl + ((mu0 - lo) / (hi - lo)) * pw
    push!(parts, string("<line x1=\"", fmt1(mx), "\" y1=\"", fmt1(pt), "\" x2=\"", fmt1(mx), "\" y2=\"", fmt1(pt + ph), "\" stroke=\"var(--color-accent)\" stroke-dasharray=\"4 4\" stroke-width=\"1.5\"/>"))

    for ti in 0:4
        tick = Float64(ti) * 0.5
        tx = pl + ((tick - lo) / (hi - lo)) * pw
        push!(parts, string("<text x=\"", fmt1(tx), "\" y=\"", fmt1(h - 12.0), "\" text-anchor=\"middle\" font-size=\"11\" font-family=\"monospace\" fill=\"var(--color-base-content)\" opacity=\"0.65\">", fmt1(tick), "</text>"))
    end
    push!(parts, "</svg>")

    push!(parts, "<div style=\"display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin-top:12px;\">")
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">Empirical mean</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;color:var(--color-primary);\">", fmt3(emp_mu), "</div></div>"))
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">True mean</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;\">", fmt3(mu0), "</div></div>"))
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">Empirical std</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;color:var(--color-secondary);\">", fmt3(emp_sd), "</div></div>"))
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">CLT std (sigma/sqrt(n))</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;\">", fmt3(theo_sd), "</div></div>"))
    push!(parts, "</div></div>")
    return HTML(join(parts))
end

# ╔═╡ c2000008-0000-4000-8000-000000000008
render_clt_svg(dist_kind, sample_n, n_trials, seed)

# ╔═╡ 00000000-0000-0000-0000-000000000001
PLUTO_PROJECT_TOML_CONTENTS = """
[deps]
PlutoUI = "7f904dfe-b85e-4ff6-b463-dae2292396a8"
Random = "9a3f8284-a2c9-5f02-9a11-845980a1fd5c"
Statistics = "10745b16-79ce-11e8-11f9-7d13ad32a3b2"

[compat]
PlutoUI = "~0.7.84"
"""

# ╔═╡ 00000000-0000-0000-0000-000000000002
PLUTO_MANIFEST_TOML_CONTENTS = """
# This file is machine-generated - editing it directly is not advised

julia_version = "1.12.7"
manifest_format = "2.0"
project_hash = "27776f705329f36844368a57bd4d6f5b528d442d"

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
# ╟─c2000002-0000-4000-8000-000000000002
# ╠═c2000001-0000-4000-8000-000000000001
# ╠═c2000010-0000-4000-8000-000000000010
# ╠═c2000011-0000-4000-8000-000000000011
# ╟─c2000003-0000-4000-8000-000000000003
# ╟─c2000004-0000-4000-8000-000000000004
# ╟─c2000005-0000-4000-8000-000000000005
# ╟─c2000006-0000-4000-8000-000000000006
# ╟─c2000008-0000-4000-8000-000000000008
# ╠═c2000012-0000-4000-8000-000000000012
# ╠═c2000013-0000-4000-8000-000000000013
# ╠═c2000014-0000-4000-8000-000000000014
# ╠═c2000015-0000-4000-8000-000000000015
# ╠═c2000016-0000-4000-8000-000000000016
# ╠═c2000017-0000-4000-8000-000000000017
# ╠═c2000018-0000-4000-8000-000000000018
# ╟─00000000-0000-0000-0000-000000000001
# ╟─00000000-0000-0000-0000-000000000002
