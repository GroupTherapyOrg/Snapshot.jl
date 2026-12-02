### A Pluto.jl notebook ###
# v0.20.28

#> [frontmatter]
#> order = "01"
#> title = "Matrix Geometry & Singular Values"
#> tags = ["linear-algebra", "svd", "geometry", "wasm"]
#> description = "Drag sliders to warp a 2x2 matrix and watch its unit circle, coordinate grid, and singular value decomposition update live in WebAssembly."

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

# ╔═╡ b1000001-0000-4000-8000-000000000001
using PlutoUI

# ╔═╡ b1000002-0000-4000-8000-000000000002
md"""
# Matrix Geometry & Singular Values

Every $2 \times 2$ real matrix $A$ maps the unit circle onto an ellipse. Its **singular value decomposition** $A = U \Sigma V^\top$ breaks that action into three simple geometric steps: rotate by $V^\top$, stretch along orthogonal axes by $\sigma_1$ and $\sigma_2$, and rotate by $U$.

Everything below the sliders runs **in your browser as WebAssembly** via `WasmTarget.jl`. Drag the sliders to shear, stretch, or rotate $A$, and switch the site theme in the top bar to see the SVG diagram reskin with the page.
"""

# ╔═╡ b1000003-0000-4000-8000-000000000003
md"""
**Rotation angle** (degrees) = $(@bind theta_deg Slider(-180:5:180, default = 25, show_value = true))
"""

# ╔═╡ b1000004-0000-4000-8000-000000000004
md"""
**Horizontal scale** $s_x$ = $(@bind sx Slider(0.2:0.1:2.2, default = 1.5, show_value = true))
"""

# ╔═╡ b1000005-0000-4000-8000-000000000005
md"""
**Vertical scale** $s_y$ = $(@bind sy Slider(0.2:0.1:2.2, default = 0.8, show_value = true))
"""

# ╔═╡ b1000006-0000-4000-8000-000000000006
md"""
**Horizontal shear** $k$ = $(@bind shear Slider(-1.5:0.1:1.5, default = 0.6, show_value = true))
"""

# ╔═╡ b1000010-0000-4000-8000-000000000010
struct SVD2x2
    a11::Float64
    a12::Float64
    a21::Float64
    a22::Float64
    s1::Float64
    s2::Float64
    det_a::Float64
    tr_a::Float64
    cond_a::Float64
    v1x::Float64
    v1y::Float64
    v2x::Float64
    v2y::Float64
    av1x::Float64
    av1y::Float64
    av2x::Float64
    av2y::Float64
end

# ╔═╡ b1000011-0000-4000-8000-000000000011
"Build A = R(theta) * Shear(k) * Diag(sx, sy) and compute its exact 2x2 SVD."
function svd_2x2(theta_deg::Int, sx::Float64, sy::Float64, shear::Float64)::SVD2x2
    th = Float64(theta_deg) * (3.141592653589793 / 180.0)
    ct = cos(th)
    st = sin(th)
    m11 = sx
    m12 = shear * sy
    m22 = sy
    a11 = ct * m11
    a12 = ct * m12 - st * m22
    a21 = st * m11
    a22 = st * m12 + ct * m22

    g11 = a11 * a11 + a21 * a21
    g12 = a11 * a12 + a21 * a22
    g22 = a12 * a12 + a22 * a22

    tr_g = g11 + g22
    diff_g = g11 - g22
    disc = sqrt(diff_g * diff_g + 4.0 * g12 * g12)
    lam1 = max(0.0, 0.5 * (tr_g + disc))
    lam2 = max(0.0, 0.5 * (tr_g - disc))
    s1 = sqrt(lam1)
    s2 = sqrt(lam2)

    phi = 0.5 * atan(2.0 * g12, diff_g)
    v1x = cos(phi)
    v1y = sin(phi)
    v2x = -v1y
    v2y = v1x

    av1x = a11 * v1x + a12 * v1y
    av1y = a21 * v1x + a22 * v1y
    av2x = a11 * v2x + a12 * v2y
    av2y = a21 * v2x + a22 * v2y

    det_a = a11 * a22 - a12 * a21
    tr_a = a11 + a22
    cond_a = s2 > 1e-9 ? s1 / s2 : 999.9
    return SVD2x2(
        a11, a12, a21, a22,
        s1, s2, det_a, tr_a, cond_a,
        v1x, v1y, v2x, v2y,
        av1x, av1y, av2x, av2y,
    )
end

# ╔═╡ b1000012-0000-4000-8000-000000000012
"Format a Float64 to two decimal places."
function fmt2(x::Float64)::String
    neg = x < 0.0
    scaled = round(Int, abs(x) * 100.0)
    whole = div(scaled, 100)
    frac = mod(scaled, 100)
    frac_str = frac < 10 ? string("0", frac) : string(frac)
    return neg ? string("-", whole, ".", frac_str) : string(whole, ".", frac_str)
end

# ╔═╡ b1000013-0000-4000-8000-000000000013
"Render the side-by-side unit circle and transformed ellipse as theme-reactive SVG."
function render_svd_scene(theta_deg::Int, sx::Float64, sy::Float64, shear::Float64)
    r = svd_2x2(theta_deg, sx, sy, shear)
    scale = 48.0
    cx1 = 150.0
    cy1 = 142.0
    cx2 = 470.0
    cy2 = 142.0

    parts = String[]
    push!(parts, "<div style=\"width:100%;max-width:660px;margin:0 auto;\">")
    push!(parts, "<svg viewBox=\"0 0 640 288\" width=\"100%\" style=\"display:block;border-radius:12px;border:1px solid color-mix(in oklab,var(--color-base-content) 14%,transparent);background:var(--color-base-200);\">")
    push!(parts, "<rect x=\"14\" y=\"14\" width=\"272\" height=\"260\" rx=\"10\" fill=\"var(--color-base-100)\" stroke=\"color-mix(in oklab,var(--color-base-content) 10%,transparent)\" stroke-width=\"1\"/>")
    push!(parts, "<rect x=\"334\" y=\"14\" width=\"292\" height=\"260\" rx=\"10\" fill=\"var(--color-base-100)\" stroke=\"color-mix(in oklab,var(--color-base-content) 10%,transparent)\" stroke-width=\"1\"/>")
    push!(parts, "<text x=\"28\" y=\"36\" font-size=\"12\" font-weight=\"600\" fill=\"var(--color-base-content)\" opacity=\"0.75\">Input space: unit circle &amp; v1, v2</text>")
    push!(parts, "<text x=\"348\" y=\"36\" font-size=\"12\" font-weight=\"600\" fill=\"var(--color-base-content)\" opacity=\"0.75\">Output space: A(S1) &amp; s1*u1, s2*u2</text>")
    push!(parts, "<line x1=\"34\" y1=\"142\" x2=\"266\" y2=\"142\" stroke=\"var(--color-base-content)\" stroke-opacity=\"0.14\" stroke-width=\"1\"/>")
    push!(parts, "<line x1=\"150\" y1=\"48\" x2=\"150\" y2=\"256\" stroke=\"var(--color-base-content)\" stroke-opacity=\"0.14\" stroke-width=\"1\"/>")
    push!(parts, "<line x1=\"350\" y1=\"142\" x2=\"610\" y2=\"142\" stroke=\"var(--color-base-content)\" stroke-opacity=\"0.14\" stroke-width=\"1\"/>")
    push!(parts, "<line x1=\"470\" y1=\"48\" x2=\"470\" y2=\"256\" stroke=\"var(--color-base-content)\" stroke-opacity=\"0.14\" stroke-width=\"1\"/>")

    for g in -2:2
        gf = Float64(g) * 0.5
        x0 = cx2 + scale * (r.a11 * (-1.5) + r.a12 * gf)
        y0 = cy2 - scale * (r.a21 * (-1.5) + r.a22 * gf)
        x1 = cx2 + scale * (r.a11 * 1.5 + r.a12 * gf)
        y1 = cy2 - scale * (r.a21 * 1.5 + r.a22 * gf)
        push!(parts, string("<line x1=\"", fmt2(x0), "\" y1=\"", fmt2(y0), "\" x2=\"", fmt2(x1), "\" y2=\"", fmt2(y1), "\" stroke=\"var(--color-primary)\" stroke-opacity=\"0.12\" stroke-width=\"1\"/>"))
        vx0 = cx2 + scale * (r.a11 * gf + r.a12 * (-1.5))
        vy0 = cy2 - scale * (r.a21 * gf + r.a22 * (-1.5))
        vx1 = cx2 + scale * (r.a11 * gf + r.a12 * 1.5)
        vy1 = cy2 - scale * (r.a21 * gf + r.a22 * 1.5)
        push!(parts, string("<line x1=\"", fmt2(vx0), "\" y1=\"", fmt2(vy0), "\" x2=\"", fmt2(vx1), "\" y2=\"", fmt2(vy1), "\" stroke=\"var(--color-primary)\" stroke-opacity=\"0.12\" stroke-width=\"1\"/>"))
    end

    push!(parts, "<circle cx=\"150\" cy=\"142\" r=\"48\" fill=\"color-mix(in oklab,var(--color-primary) 10%,transparent)\" stroke=\"var(--color-primary)\" stroke-width=\"2\"/>")

    push!(parts, "<polygon points=\"")
    nseg = 64
    for i in 0:(nseg - 1)
        ang = (6.283185307179586 * Float64(i)) / Float64(nseg)
        ux = cos(ang)
        uy = sin(ang)
        ex = cx2 + scale * (r.a11 * ux + r.a12 * uy)
        ey = cy2 - scale * (r.a21 * ux + r.a22 * uy)
        if i > 0
            push!(parts, " ")
        end
        push!(parts, string(fmt2(ex), ",", fmt2(ey)))
    end
    push!(parts, "\" fill=\"color-mix(in oklab,var(--color-primary) 14%,transparent)\" stroke=\"var(--color-primary)\" stroke-width=\"2.2\"/>")

    v1px = fmt2(cx1 + scale * r.v1x)
    v1py = fmt2(cy1 - scale * r.v1y)
    v2px = fmt2(cx1 + scale * r.v2x)
    v2py = fmt2(cy1 - scale * r.v2y)
    push!(parts, string("<line x1=\"150\" y1=\"142\" x2=\"", v1px, "\" y2=\"", v1py, "\" stroke=\"var(--color-primary)\" stroke-width=\"3\" stroke-linecap=\"round\"/>"))
    push!(parts, string("<circle cx=\"", v1px, "\" cy=\"", v1py, "\" r=\"4\" fill=\"var(--color-primary)\"/>"))
    push!(parts, string("<line x1=\"150\" y1=\"142\" x2=\"", v2px, "\" y2=\"", v2py, "\" stroke=\"var(--color-secondary)\" stroke-width=\"3\" stroke-linecap=\"round\"/>"))
    push!(parts, string("<circle cx=\"", v2px, "\" cy=\"", v2py, "\" r=\"4\" fill=\"var(--color-secondary)\"/>"))

    av1px = fmt2(cx2 + scale * r.av1x)
    av1py = fmt2(cy2 - scale * r.av1y)
    av2px = fmt2(cx2 + scale * r.av2x)
    av2py = fmt2(cy2 - scale * r.av2y)
    push!(parts, string("<line x1=\"470\" y1=\"142\" x2=\"", av1px, "\" y2=\"", av1py, "\" stroke=\"var(--color-primary)\" stroke-width=\"3\" stroke-linecap=\"round\"/>"))
    push!(parts, string("<circle cx=\"", av1px, "\" cy=\"", av1py, "\" r=\"4.5\" fill=\"var(--color-primary)\"/>"))
    push!(parts, string("<line x1=\"470\" y1=\"142\" x2=\"", av2px, "\" y2=\"", av2py, "\" stroke=\"var(--color-secondary)\" stroke-width=\"3\" stroke-linecap=\"round\"/>"))
    push!(parts, string("<circle cx=\"", av2px, "\" cy=\"", av2py, "\" r=\"4.5\" fill=\"var(--color-secondary)\"/>"))

    push!(parts, "<text x=\"310\" y=\"147\" text-anchor=\"middle\" font-size=\"16\" font-weight=\"700\" fill=\"var(--color-primary)\">A</text>")
    push!(parts, "<line x1=\"292\" y1=\"156\" x2=\"326\" y2=\"156\" stroke=\"var(--color-primary)\" stroke-width=\"1.8\"/>")
    push!(parts, "</svg>")

    push!(parts, "<div style=\"display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin-top:12px;\">")
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">Singular value s1</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;color:var(--color-primary);\">", fmt2(r.s1), "</div></div>"))
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">Singular value s2</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;color:var(--color-secondary);\">", fmt2(r.s2), "</div></div>"))
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">Condition k(A)</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;\">", fmt2(r.cond_a), "</div></div>"))
    push!(parts, string("<div style=\"padding:10px 12px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\"><div style=\"font-size:11px;opacity:0.65;\">Area scale |det(A)|</div><div style=\"font-family:monospace;font-size:16px;font-weight:700;\">", fmt2(abs(r.det_a)), "</div></div>"))
    push!(parts, "</div></div>")
    return HTML(join(parts))
end

# ╔═╡ b1000008-0000-4000-8000-000000000008
render_svd_scene(theta_deg, sx, sy, shear)

# ╔═╡ b1000014-0000-4000-8000-000000000014
function render_svd_summary(theta_deg::Int, sx::Float64, sy::Float64, shear::Float64)
    r = svd_2x2(theta_deg, sx, sy, shear)
    return HTML(string(
        "<div style=\"font-family:monospace;font-size:13px;padding:10px 14px;border-radius:10px;border:1px solid color-mix(in oklab,var(--color-base-content) 12%,transparent);background:var(--color-base-100);\">",
        "A = [", fmt2(r.a11), " ", fmt2(r.a12), "; ", fmt2(r.a21), " ", fmt2(r.a22), "] &nbsp;|&nbsp; ",
        "tr(A) = ", fmt2(r.tr_a), " &nbsp;|&nbsp; ",
        "det(A) = ", fmt2(r.det_a),
        "</div>",
    ))
end

# ╔═╡ b1000009-0000-4000-8000-000000000009
render_svd_summary(theta_deg, sx, sy, shear)

# ╔═╡ 00000000-0000-0000-0000-000000000001
PLUTO_PROJECT_TOML_CONTENTS = """
[deps]
PlutoUI = "7f904dfe-b85e-4ff6-b463-dae2292396a8"

[compat]
PlutoUI = "~0.7.84"
"""

# ╔═╡ 00000000-0000-0000-0000-000000000002
PLUTO_MANIFEST_TOML_CONTENTS = """
# This file is machine-generated - editing it directly is not advised

julia_version = "1.12.7"
manifest_format = "2.0"
project_hash = "e51d132baf14266a6b753ddff736468827128fb0"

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
# ╟─b1000002-0000-4000-8000-000000000002
# ╠═b1000001-0000-4000-8000-000000000001
# ╟─b1000003-0000-4000-8000-000000000003
# ╟─b1000004-0000-4000-8000-000000000004
# ╟─b1000005-0000-4000-8000-000000000005
# ╟─b1000006-0000-4000-8000-000000000006
# ╟─b1000008-0000-4000-8000-000000000008
# ╟─b1000009-0000-4000-8000-000000000009
# ╠═b1000010-0000-4000-8000-000000000010
# ╠═b1000011-0000-4000-8000-000000000011
# ╠═b1000012-0000-4000-8000-000000000012
# ╠═b1000013-0000-4000-8000-000000000013
# ╠═b1000014-0000-4000-8000-000000000014
# ╟─00000000-0000-0000-0000-000000000001
# ╟─00000000-0000-0000-0000-000000000002
