### A Pluto.jl notebook ###
# v0.20.28

#> [frontmatter]
#> order = "00"
#> title = "Interactive 3D Surfaces & Chaos in WebAssembly"
#> tags = ["3d", "wasmmakie", "axis3", "chaos", "wasm"]
#> description = "Orbit a Blinn-Phong shaded 3D wave surface and explore the Lorenz strange attractor live in WebAssembly with WasmMakie Axis3 — zero server, zero WebGL."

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

# ╔═╡ a3000001-0000-4000-8000-000000000001
using PlutoUI, WasmMakie

# ╔═╡ a3000002-0000-4000-8000-000000000002
PlutoUI.TableOfContents()

# ╔═╡ a3000003-0000-4000-8000-000000000003
md"""
# Interactive 3D Surfaces & Chaos in WebAssembly

Every figure in this notebook is a real `WasmMakie.Axis3` scene compiled from Julia to WebAssembly and rasterized with a pure-Julia z-buffered Blinn-Phong triangle shader directly onto an HTML `<canvas>` — **no Julia server, no Three.js, and no WebGL**.

Drag any slider below to orbit the 3D camera, reshape the wave interference field, or sweep the Rayleigh parameter of the Lorenz attractor in real time.
"""

# ╔═╡ a3000004-0000-4000-8000-000000000004
md"""
## 1. 3D Wave Interference Surface

We evaluate the radially damped interference field

$$z(x, y) = \frac{\sin(\omega r)}{r}, \qquad r = \sqrt{x^2 + y^2}$$

on a $25 \times 25$ grid and shade every quad with `WasmMakie.surface!` plus an optional `WasmMakie.wireframe!` mesh and `Colorbar`.
"""

# ╔═╡ a3000005-0000-4000-8000-000000000005
md"""
**Camera azimuth** (deg) = $(@bind wave_az Slider(0:5:360, default = 230, show_value = true))
"""

# ╔═╡ a3000006-0000-4000-8000-000000000006
md"""
**Camera elevation** (deg) = $(@bind wave_el Slider(-60:5:75, default = 25, show_value = true))
"""

# ╔═╡ a3000007-0000-4000-8000-000000000007
md"""
**Wave frequency** $\omega$ = $(@bind wave_freq Slider(0.5:0.1:2.5, default = 1.0, show_value = true))
"""

# ╔═╡ a3000008-0000-4000-8000-000000000008
md"""
**Colormap** (1: viridis, 2: plasma, 3: inferno, 4: coolwarm) = $(@bind wave_cmap Slider(1:1:4, default = 1, show_value = true))
"""

# ╔═╡ a3000009-0000-4000-8000-000000000009
md"""
**Overlay wireframe** = $(@bind wave_wire CheckBox(default = true))
"""

# ╔═╡ a3000013-0000-4000-8000-000000000013
md"""
## 2. The Lorenz Strange Attractor

The classic atmospheric convection system

$$\dot{x} = \sigma (y - x), \qquad \dot{y} = x (\rho - z) - y, \qquad \dot{z} = x y - \beta z$$

with $\sigma = 10$ and $\beta = 8/3$ transitions from decaying spirals ($\rho < 24.74$) to the iconic chaotic butterfly ($\rho = 28$). Below, WebAssembly integrates 1,400 time steps on every slider event and shades the 3D trajectory by instantaneous speed $\|v\|$.
"""

# ╔═╡ a3000014-0000-4000-8000-000000000014
md"""
**Lorenz azimuth** (deg) = $(@bind lorenz_az Slider(0:5:360, default = 225, show_value = true))
"""

# ╔═╡ a3000015-0000-4000-8000-000000000015
md"""
**Lorenz elevation** (deg) = $(@bind lorenz_el Slider(-60:5:75, default = 20, show_value = true))
"""

# ╔═╡ a3000016-0000-4000-8000-000000000016
md"""
**Rayleigh number** $\rho$ = $(@bind lorenz_rho Slider(14:2:42, default = 28, show_value = true))
"""

# ╔═╡ a3000020-0000-4000-8000-000000000020
md"""
## 3. Dynamical Regime Summary
"""

# ╔═╡ a3000019-0000-4000-8000-000000000019
md"""
For $\rho < 24.74$, trajectories spiral inward toward two symmetric fixed points at $(\pm\sqrt{\beta(\rho - 1)},\, \pm\sqrt{\beta(\rho - 1)},\, \rho - 1)$. Above the critical subcritical Hopf threshold $\rho_H \approx 24.74$, both equilibria lose stability and the flow settles onto the iconic two-lobed strange attractor.

Both 3D scenes above run 100% locally in your browser: every slider event invokes a standalone Julia WasmGC module compiled by `WasmTarget.jl` and rasterized through `WasmMakie.Axis3`.
"""

# ╔═╡ a3000010-0000-4000-8000-000000000010
function _wave_cmap_spec(idx::Int64)::WasmMakie.ColormapSpec
    if idx == Int64(2)
        return WasmMakie.to_colormap_spec(:plasma)
    elseif idx == Int64(3)
        return WasmMakie.to_colormap_spec(:inferno)
    elseif idx == Int64(4)
        return WasmMakie.to_colormap_spec(:coolwarm)
    end
    return WasmMakie.to_colormap_spec(:viridis)
end

# ╔═╡ a3000011-0000-4000-8000-000000000011
function build_wave_surface(az_deg::Int64, el_deg::Int64, freq::Float64, cmap_idx::Int64, show_wire::Bool)
    az = Float64(az_deg) * 0.017453292519943295
    el = Float64(el_deg) * 0.017453292519943295
    cmap = _wave_cmap_spec(cmap_idx)

    fig = WasmMakie.Figure(size = (760.0, 440.0))
    ax = WasmMakie.Axis3(
        fig[1, 1];
        title = "3D Wave Interference Surface",
        xlabel = "x",
        ylabel = "y",
        zlabel = "sinc(w r)",
        azimuth = az,
        elevation = el,
        perspectiveness = 0.25,
    )

    nx = Int64(25)
    ny = Int64(25)
    xs = Vector{Float64}(undef, nx)
    ys = Vector{Float64}(undef, ny)
    i = Int64(1)
    while i <= nx
        xs[i] = -6.0 + 12.0 * Float64(i - Int64(1)) / Float64(nx - Int64(1))
        i = i + Int64(1)
    end
    j = Int64(1)
    while j <= ny
        ys[j] = -6.0 + 12.0 * Float64(j - Int64(1)) / Float64(ny - Int64(1))
        j = j + Int64(1)
    end

    zs = Vector{Float64}(undef, nx * ny)
    j = Int64(1)
    while j <= ny
        yj = ys[j]
        i = Int64(1)
        while i <= nx
            xi = xs[i]
            r = sqrt(xi * xi + yj * yj)
            wr = freq * r
            zs[i + (j - Int64(1)) * nx] = wr == 0.0 ? 1.0 : sin(wr) / wr
            i = i + Int64(1)
        end
        j = j + Int64(1)
    end

    sf = WasmMakie.surface!(ax, xs, ys, zs, nx, ny; colormap = cmap)
    if show_wire
        WasmMakie.wireframe!(ax, xs, ys, zs, nx, ny; color = (0.0, 0.0, 0.0, 0.22), linewidth = 0.6)
    end
    WasmMakie.Colorbar(fig[1, 2], sf; label = "Amplitude")
    return fig
end

# ╔═╡ a3000012-0000-4000-8000-000000000012
build_wave_surface(Int64(wave_az), Int64(wave_el), Float64(wave_freq), Int64(wave_cmap), Bool(wave_wire))

# ╔═╡ a3000017-0000-4000-8000-000000000017
function build_lorenz_attractor(az_deg::Int64, el_deg::Int64, rho_i::Int64)
    az = Float64(az_deg) * 0.017453292519943295
    el = Float64(el_deg) * 0.017453292519943295
    rho = Float64(rho_i)
    sigma = 10.0
    beta = 8.0 / 3.0
    dt = 0.008

    fig = WasmMakie.Figure(size = (760.0, 440.0))
    ax = WasmMakie.Axis3(
        fig[1, 1];
        title = "Lorenz Strange Attractor",
        xlabel = "x",
        ylabel = "y",
        zlabel = "z",
        azimuth = az,
        elevation = el,
        perspectiveness = 0.25,
    )

    n = Int64(1400)
    xs = Vector{Float64}(undef, n)
    ys = Vector{Float64}(undef, n)
    zs = Vector{Float64}(undef, n)
    cs = Vector{Float64}(undef, n)
    x = 1.0
    y = 1.0
    z = 1.0
    i = Int64(1)
    while i <= n
        xs[i] = x
        ys[i] = y
        zs[i] = z
        dx = sigma * (y - x)
        dy = x * (rho - z) - y
        dz = x * y - beta * z
        cs[i] = sqrt(dx * dx + dy * dy + dz * dz)
        x = x + dt * dx
        y = y + dt * dy
        z = z + dt * dz
        i = i + Int64(1)
    end

    ln = WasmMakie.lines!(ax, xs, ys, zs; color = cs, colormap = :plasma, linewidth = 1.7)
    WasmMakie.scatter!(
        ax,
        Float64[xs[1], xs[n]],
        Float64[ys[1], ys[n]],
        Float64[zs[1], zs[n]];
        color = Float64[cs[1], cs[n]],
        colormap = :plasma,
        markersize = 10.0,
        strokecolor = :black,
        strokewidth = 1.0,
    )
    WasmMakie.Colorbar(fig[1, 2], ln; label = "Speed ||v||")
    return fig
end

# ╔═╡ a3000018-0000-4000-8000-000000000018
build_lorenz_attractor(Int64(lorenz_az), Int64(lorenz_el), Int64(lorenz_rho))

# ╔═╡ 00000000-0000-0000-0000-000000000001
PLUTO_PROJECT_TOML_CONTENTS = """
[deps]
PlutoUI = "7f904dfe-b85e-4ff6-b463-dae2292396a8"
WasmMakie = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"

[compat]
PlutoUI = "~0.7.84"
WasmMakie = "~0.3.0"
"""

# ╔═╡ 00000000-0000-0000-0000-000000000002
PLUTO_MANIFEST_TOML_CONTENTS = """
# This file is machine-generated - editing it directly is not advised

julia_version = "1.12.7"
manifest_format = "2.0"
project_hash = "09716884f0de10305c23f2bdc4a4d8cadfe01955"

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
git-tree-sha1 = "177383cef32f62e79813bcf9ad0ff0dd8bf8691b"
uuid = "782397d3-b2e0-4093-86f4-3070b4a5c6bd"
version = "0.3.0"

    [deps.WasmMakie.extensions]
    WasmMakieTherapyExt = "Therapy"

    [deps.WasmMakie.weakdeps]
    Therapy = "b2c3d4e5-f6a7-8901-bcde-f12345678901"

[[deps.WasmTarget]]
deps = ["Binaryen_jll", "LinearAlgebra", "Random"]
git-tree-sha1 = "53271062efb2c51bec3eaa29267f818a8c9d5495"
uuid = "9f3a1415-1112-405b-ae89-c61daf9872bd"
version = "0.7.1"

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
# ╟─a3000002-0000-4000-8000-000000000002
# ╟─a3000003-0000-4000-8000-000000000003
# ╟─a3000004-0000-4000-8000-000000000004
# ╟─a3000005-0000-4000-8000-000000000005
# ╟─a3000006-0000-4000-8000-000000000006
# ╟─a3000007-0000-4000-8000-000000000007
# ╟─a3000008-0000-4000-8000-000000000008
# ╟─a3000009-0000-4000-8000-000000000009
# ╟─a3000012-0000-4000-8000-000000000012
# ╟─a3000013-0000-4000-8000-000000000013
# ╟─a3000014-0000-4000-8000-000000000014
# ╟─a3000015-0000-4000-8000-000000000015
# ╟─a3000016-0000-4000-8000-000000000016
# ╟─a3000018-0000-4000-8000-000000000018
# ╟─a3000020-0000-4000-8000-000000000020
# ╟─a3000019-0000-4000-8000-000000000019
# ╠═a3000001-0000-4000-8000-000000000001
# ╠═a3000010-0000-4000-8000-000000000010
# ╠═a3000011-0000-4000-8000-000000000011
# ╠═a3000017-0000-4000-8000-000000000017
# ╟─00000000-0000-0000-0000-000000000001
# ╟─00000000-0000-0000-0000-000000000002
