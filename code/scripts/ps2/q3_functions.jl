# =====================================================================
# q3_functions.jl -- functions for Problem Set 2, Question 3
# (unobserved auction heterogeneity: Kotlarski deconvolution, normal and
#  Hermite likelihoods, GPV).  Loaded from ps2_q3.ipynb with include().
# =====================================================================
using Statistics, LinearAlgebra, Random, Printf
using Plots, QuadGK, StatsFuns, KernelDensity, Distributions, Optim
using FastGaussQuadrature, DataFrames

# ---------------------------------------------------------------------
# 0. Primitives: value distribution, equilibrium bid, simulation
# ---------------------------------------------------------------------
const mu, sd, VMAX = 1.0, 0.2, 5.0          # V = exp(Z) | exp(Z) <= 5,  Z ~ N(1, 0.2^2)
const SD_U = 0.2                             # sd of the auction-level shock U
const TRUNC = normcdf((log(VMAX) - mu) / sd) # P(exp(Z) <= 5)

F_true(v)    = v <= 0 ? 0.0 : min(normcdf((log(v) - mu) / sd) / TRUNC, 1.0)
f_true(v)    = (0 < v <= VMAX) ? normpdf((log(v) - mu) / sd) / (sd * v * TRUNC) : 0.0
Finv_true(u) = exp(mu + sd * norminvcdf(u * TRUNC))

# equilibrium bidding function  b_N(v) = v - int_0^v (F(s)/F(v))^(N-1) ds
function bid(v, N)
    v <= 0 && return 0.0
    logF(s) = normlogcdf((log(s) - mu) / sd)   # truncation constant cancels in the ratio
    lFv = logF(v)
    S, _ = quadgk(s -> exp((N - 1) * (logF(s) - lFv)), 0.0, v; rtol = 1e-10, atol = 1e-14)
    return v - S
end

function draw_value()
    while true
        x = exp(mu + sd * randn())
        x <= VMAX && return x
    end
end

struct Auctions
    N::Vector{Int}
    V::Vector{Vector{Float64}}   # baseline values V_it
    A::Vector{Vector{Float64}}   # baseline bids  A_it = b_N(V_it)
    u::Vector{Float64}           # auction shock U_t
    B::Vector{Vector{Float64}}   # observed bids  B_it = exp(U_t) A_it
end

function simulate_auctions_shock(T, Np = 3; sd_u = SD_U)
    Ns = fill(Np, T)
    V  = [[draw_value() for _ in 1:N] for N in Ns]
    A  = [bid.(v, N) for (v, N) in zip(V, Ns)]
    u  = randn(T) .* sd_u
    B  = [exp(u[t]) .* A[t] for t in 1:T]
    return Auctions(Ns, V, A, u, B)
end

# first n auctions of a sample
subsample(a::Auctions, n) = Auctions(a.N[1:n], a.V[1:n], a.A[1:n], a.u[1:n], a.B[1:n])

# log bids of the first two bidder labels:  Z1 = U + X1,  Z2 = U + X2
logbids(a::Auctions) = (Z1 = [log(b[1]) for b in a.B], Z2 = [log(b[2]) for b in a.B])

# ---------------------------------------------------------------------
# 1. Small numerical helpers
# ---------------------------------------------------------------------
function trapz(x, y)
    s = 0.0
    @inbounds for i in 1:length(x)-1
        s += (x[i+1] - x[i]) * (y[i+1] + y[i]) / 2
    end
    return s
end

function cumtrapz(x, y)
    out = zeros(length(x))
    @inbounds for i in 2:length(x)
        out[i] = out[i-1] + (x[i] - x[i-1]) * (y[i] + y[i-1]) / 2
    end
    return out
end

# piecewise-linear interpolation with constant extrapolation values
function interp(xs, ys, x; left = 0.0, right = 0.0)
    x < xs[1]   && return left
    x > xs[end] && return right
    i = clamp(searchsortedlast(xs, x), 1, length(xs) - 1)
    w = (x - xs[i]) / (xs[i+1] - xs[i])
    return (1 - w) * ys[i] + w * ys[i+1]
end

# Gauss-Legendre nodes/weights on [lo, hi]
function gl_nodes(lo, hi, M)
    x, w = gausslegendre(M)
    return ((hi - lo) / 2 .* x .+ (hi + lo) / 2, (hi - lo) / 2 .* w)
end

# a "density object": grid, density and CDF (CDF by cumulative trapezoid)
function make_density(x, f)
    F = cumtrapz(x, f)
    return (; x = collect(x), f = collect(f), F)
end
dens_pdf(d, x) = interp(d.x, d.f, x)
dens_cdf(d, x) = interp(d.x, d.F, x; left = 0.0, right = d.F[end])

# ---------------------------------------------------------------------
# 2. True distributions of U, X and of the scaled values
# ---------------------------------------------------------------------
true_U(; sd_u = SD_U, grid = range(-1, 1, length = 801)) =
    make_density(grid, normpdf.(0.0, sd_u, grid))

# X = log b_N(V): CDF F_X(x(v)) = F_V(v),  f_X = f_V / (dx/dv)
function true_X(N = 3; ngrid = 1500, vlo = 0.8)
    vs = collect(range(vlo, VMAX, length = ngrid))
    xs = log.(bid.(vs, N))
    @assert all(diff(xs) .> 0) "bid function not increasing"
    dx = similar(xs)
    dx[1] = (xs[2] - xs[1]) / (vs[2] - vs[1]); dx[end] = (xs[end] - xs[end-1]) / (vs[end] - vs[end-1])
    for i in 2:ngrid-1
        dx[i] = (xs[i+1] - xs[i-1]) / (vs[i+1] - vs[i-1])
    end
    fx = f_true.(vs) ./ dx
    Fx = F_true.(vs)
    mean_x = trapz(vs, xs .* f_true.(vs))
    var_x  = trapz(vs, (xs .- mean_x) .^ 2 .* f_true.(vs))
    return (; v = vs, x = xs, f = fx, F = Fx, mean = mean_x, sd = sqrt(var_x))
end
tx_pdf(tX, x) = interp(tX.x, tX.f, x)
tx_cdf(tX, x) = interp(tX.x, tX.F, x; left = 0.0, right = 1.0)

# distribution of the scaled value exp(U) V  (U ~ N(0, sd_u^2) independent of V)
function scaled_value_dist(w; sd_u = SD_U, M = 200)
    us, ws = gl_nodes(-5 * sd_u, 5 * sd_u, M)
    pu = normpdf.(0.0, sd_u, us) .* ws
    Fw = sum(pu .* [F_true(w * exp(-u)) for u in us])
    fw = sum(pu .* [f_true(w * exp(-u)) * exp(-u) for u in us])
    return (F = Fw, f = fw)
end

# ---------------------------------------------------------------------
# 3. Naive GPV (a): pooled bids, no control for the auction shock
# ---------------------------------------------------------------------
const TRIM = 0.025
bw_rule(x) = 0.9 * min(std(x), (quantile(x, 0.75) - quantile(x, 0.25)) / 1.34) * length(x)^(-1/5)

function gpv(b::Vector{Float64}, N::Int; trim = TRIM)
    n    = length(b)
    h    = bw_rule(b)
    kd   = kde(b; bandwidth = h)
    ord  = sortperm(b); rank = similar(ord); rank[ord] = 1:n
    lo, hi = quantile(b, trim), quantile(b, 1 - trim)
    keep = (b .>= lo) .& (b .<= hi)
    vhat = [b[i] + (rank[i] / n) / ((N - 1) * pdf(kd, b[i])) for i in findall(keep)]
    return (; N, n, h, keep, vhat, n_lo = count(<(lo), b), n_hi = count(>(hi), b), kd)
end

# CDF of the recovered values; trimmed observations are counted at the ends
function gpv_cdf(res)
    vs = sort(res.vhat)
    F(v) = (res.n_lo + searchsortedlast(vs, v)) / res.n
    return (; F, vs)
end

# density of the recovered values (Gaussian KDE, scaled by the kept share)
function gpv_pdf(res; h = bw_rule(res.vhat))
    kd = kde(res.vhat; bandwidth = h)
    share = length(res.vhat) / res.n
    return v -> share * pdf(kd, v)
end

# ---------------------------------------------------------------------
# 4. Kotlarski deconvolution (b)-(c)
# ---------------------------------------------------------------------
# sample analogues on a symmetric frequency grid  t in [-cmax, cmax]:
#   Psi(0,t)   = mean exp(i t Z2)
#   dPsi(0,t)  = mean i Z1 exp(i t Z2)        (derivative wrt s at s = 0)
#   Psi(t,0)   = mean exp(i t Z1)
function cf_estimates(Z1, Z2; cmax = 20.0, dt = 0.01)
    ts = collect(-cmax:dt:cmax); n = length(ts); T = length(Z1)
    Psi0t  = zeros(ComplexF64, n); dPsi0t = zeros(ComplexF64, n); Psit0 = zeros(ComplexF64, n)
    for chunk in Iterators.partition(1:n, 400)
        tb = ts[chunk]
        E2 = exp.(im .* (Z2 * tb'))
        Psi0t[chunk]  = vec(sum(E2, dims = 1)) ./ T
        dPsi0t[chunk] = vec(sum(im .* Z1 .* E2, dims = 1)) ./ T
        E1 = exp.(im .* (Z1 * tb'))
        Psit0[chunk]  = vec(sum(E1, dims = 1)) ./ T
    end
    return (; ts, dt, T, Psi0t, dPsi0t, Psit0, m1 = mean(Z1))
end

# safeguard against small denominators: keep the phase, floor the modulus at delta
function guard(z, delta)
    a = abs(z)
    return a >= delta ? z : (a == 0 ? complex(delta) : z * (delta / a))
end

# phi_U(t) = exp{ int_0^t dPsi(0,v)/Psi(0,v) dv - i t E[Z1] },  phi_X = Psi(t,0)/phi_U
function kotlarski(est; delta = 1 / sqrt(est.T))
    ts, dt = est.ts, est.dt
    n = length(ts); i0 = argmin(abs.(ts))
    ratio = est.dPsi0t ./ guard.(est.Psi0t, delta)
    I = zeros(ComplexF64, n)
    for k in i0+1:n;      I[k] = I[k-1] + (ratio[k-1] + ratio[k]) / 2 * dt; end
    for k in i0-1:-1:1;   I[k] = I[k+1] - (ratio[k+1] + ratio[k]) / 2 * dt; end
    phiU = exp.(I .- im .* ts .* est.m1)
    phiX = est.Psit0 ./ guard.(phiU, delta)
    return (; ts, phiU, phiX, delta)
end

# taper w(x) = (1 - x^2)^3 on [-1, 1]
taper(x) = abs(x) <= 1 ? (1 - x^2)^3 : 0.0

# regularised Fourier inversion  f(y) = 1/(2 pi) int_{-c}^{c} e^{-ity} phi(t) w(t/c) dt
function invert_cf(ts, phi, c, ys; w = taper)
    sel = findall(t -> abs(t) <= c, ts)
    W   = w.(ts[sel] ./ c)
    dt  = ts[2] - ts[1]
    return (exp.(-im .* (ys * ts[sel]')) * (phi[sel] .* W)) .* (dt / (2pi))
end

# diagnostics of a raw (complex) inverted density
function density_diagnostics(ys, f)
    fr = real.(f)
    return (; imag_max = maximum(abs.(imag.(f))),
              mass = trapz(ys, fr),
              neg_mass = trapz(ys, max.(-fr, 0.0)),
              min_f = minimum(fr),
              n_neg = count(<(0), fr), n = length(fr))
end

# correction: drop imaginary part, set negatives to zero, renormalise to mass one
function correct_density(ys, f)
    fc = max.(real.(f), 0.0)
    fc ./= trapz(ys, fc)
    return make_density(ys, fc)
end

# first frequency at which |Psi(0,t)| falls below 2/sqrt(T)
function choose_cutoff(est; mult = 2.0)
    pos = findall(>=(0), est.ts)
    thr = mult / sqrt(est.T)
    k = findfirst(i -> abs(est.Psi0t[i]) < thr, pos)
    return est.ts[pos[k]]
end

# run the whole estimator for one sample and a list of cutoffs
function deconvolve(Z1, Z2, cs, ygrid_U, ygrid_X; cmax = 20.0, dt = 0.01)
    est = cf_estimates(Z1, Z2; cmax, dt)
    kot = kotlarski(est)
    out = map(cs) do c
        fU = invert_cf(kot.ts, kot.phiU, c, ygrid_U)
        fX = invert_cf(kot.ts, kot.phiX, c, ygrid_X)
        (; c, U_raw = fU, X_raw = fX,
           U_diag = density_diagnostics(ygrid_U, fU), X_diag = density_diagnostics(ygrid_X, fX),
           U = correct_density(ygrid_U, fU), X = correct_density(ygrid_X, fX))
    end
    return (; est, kot, out)
end

# integrated squared error of a density object against a true pdf function
ise(d, pdf_true) = trapz(d.x, (d.f .- pdf_true.(d.x)) .^ 2)

# ---------------------------------------------------------------------
# 5. Likelihood with quadrature: l_t = log int fU(u) fX(Z1-u) fX(Z2-u) du
# ---------------------------------------------------------------------
# fU_vals: fU at the quadrature nodes (vector); fX: vectorised density function
function loglik_quad(Z1, Z2, fU_vals, fX, qd)
    X1 = fX(Z1 .- qd.u')
    X2 = fX(Z2 .- qd.u')
    L  = (X1 .* X2) * (qd.w .* fU_vals)
    return sum(log.(max.(L, 1e-300)))
end
make_quad(lo = -1.2, hi = 1.2, M = 300) = (; zip((:u, :w), gl_nodes(lo, hi, M))...)

# ---- (d) normal fit, E[U] = 0.  params = (sigma_u, mu_x, sigma_x)
function normal_start(Z1, Z2)
    (sigma_u = sqrt(max(cov(Z1, Z2), 1e-8)),            # Cov(Z1,Z2) = Var(U)
     mu_x    = mean(Z1),                                 # E[Z] = E[X] since E[U] = 0
     sigma_x = sqrt(var(Z1 .- Z2) / 2))                  # Var(Z1-Z2) = 2 Var(X)
end

function normal_loglik(p, Z1, Z2, qd)
    su, mx, sx = exp(p[1]), p[2], exp(p[3])
    return loglik_quad(Z1, Z2, normpdf.(0.0, su, qd.u), y -> normpdf.(mx, sx, y), qd)
end

function fit_normal(Z1, Z2, qd)
    s0 = normal_start(Z1, Z2)
    p0 = [log(s0.sigma_u), s0.mu_x, log(s0.sigma_x)]
    res = optimize(p -> -normal_loglik(p, Z1, Z2, qd), p0, BFGS(), Optim.Options(iterations = 500))
    p = Optim.minimizer(res)
    return (; sigma_u = exp(p[1]), mu_x = p[2], sigma_x = exp(p[3]),
              loglik = -Optim.minimum(res), start = s0, converged = Optim.converged(res))
end

# ---------------------------------------------------------------------
# 6. Hermite specification (e)-(f)
# ---------------------------------------------------------------------
# normalised probabilists' Hermite polynomials h_0..h_K evaluated on an array z
function hermite_basis(z::AbstractArray, K)
    zz = vec(z)
    H = zeros(length(zz), K + 1)
    H[:, 1] .= 1.0
    K >= 1 && (H[:, 2] .= zz)
    for k in 1:K-1
        H[:, k+2] = (zz .* H[:, k+1] .- sqrt(k) .* H[:, k]) ./ sqrt(k + 1)
    end
    return H
end

# f_Y(y) = (1/s) phi(z) [sum_k theta_k h_k(z)]^2,  z = (y - m)/s
function hermite_pdf(y::AbstractArray, m, s, theta)
    z = (y .- m) ./ s
    p = hermite_basis(z, length(theta) - 1) * theta
    return reshape(normpdf.(vec(z)) .* p .^ 2 ./ s, size(y))
end

# angles (K of them) -> unit vector theta in R^(K+1)
function angles_to_theta(phi)
    K = length(phi); th = zeros(K + 1); prod_sin = 1.0
    for k in 1:K
        th[k] = prod_sin * cos(phi[k]); prod_sin *= sin(phi[k])
    end
    th[K+1] = prod_sin
    return th
end

# E[z] under phi(z) p(z)^2  = 2 sum_k theta_{k-1} theta_k sqrt(k)   (since z h_k = sqrt(k+1) h_{k+1} + sqrt(k) h_{k-1})
hermite_Ez(theta) = 2 * sum(theta[k] * theta[k+1] * sqrt(k) for k in 1:length(theta)-1)

# numerical check of the same quantity, and the variance of z
function hermite_z_moments(theta; M = 400)
    z, w = gl_nodes(-12.0, 12.0, M)
    wt = w .* normpdf.(z) .* (hermite_basis(z, length(theta) - 1) * theta) .^ 2
    Ez = sum(wt .* z); Ez2 = sum(wt .* z .^ 2)
    return (; mass = sum(wt), Ez, Vz = Ez2 - Ez^2)
end

# mean and sd of Y implied by (m, s, theta)
function hermite_moments(m, s, theta)
    zm = hermite_z_moments(theta)
    return (mean = m + s * zm.Ez, sd = s * sqrt(zm.Vz), mass = zm.mass)
end

# L2 projection of the true density on the Hermite basis (reference for "true" theta)
function hermite_projection(f_true_fun, m, s, K; M = 2000)
    z, w = gl_nodes(-10.0, 10.0, M)
    g = [sqrt(max(s * f_true_fun(m + s * zi) / normpdf(zi), 0.0)) for zi in z]   # sqrt(s f / phi)
    H = hermite_basis(z, K)
    th = [sum(w .* normpdf.(z) .* g .* H[:, k+1]) for k in 0:K]
    return th ./ norm(th)
end

# (f) estimation: m_X, s_X, s_U fixed at normal fit, theta_U, theta_X free (K = 2)
function hermite_loglik(phi, nrm, Z1, Z2, qd)
    K = length(phi) ÷ 2
    thU = angles_to_theta(phi[1:K]); thX = angles_to_theta(phi[K+1:2K])
    mU  = -nrm.sigma_u * hermite_Ez(thU)                      # imposes E[U] = 0
    fU  = hermite_pdf(qd.u, mU, nrm.sigma_u, thU)
    return loglik_quad(Z1, Z2, fU, y -> hermite_pdf(y, nrm.mu_x, nrm.sigma_x, thX), qd)
end

# make theta sign-unique (theta and -theta give the same density)
canon(th) = th[findfirst(!=(0), round.(th, digits = 10))] < 0 ? -th : th

function fit_hermite(Z1, Z2, nrm, qd, starts; K = 2, iterations = 5000)
    fits = map(starts) do ph0
        res = optimize(p -> -hermite_loglik(p, nrm, Z1, Z2, qd), ph0, NelderMead(),
                       Optim.Options(iterations = iterations, g_tol = 1e-9))
        p = Optim.minimizer(res)
        (; start_phi = ph0, phi = p, loglik = -Optim.minimum(res),
           thU0 = canon(angles_to_theta(ph0[1:K])),   thX0 = canon(angles_to_theta(ph0[K+1:2K])),
           thU  = canon(angles_to_theta(p[1:K])),     thX  = canon(angles_to_theta(p[K+1:2K])),
           converged = Optim.converged(res))
    end
    best = fits[argmax([f.loglik for f in fits])]
    return (; fits, best)
end

# density object of the fitted Hermite component on a grid
function hermite_density(grid, m, s, theta)
    make_density(grid, hermite_pdf(collect(grid), m, s, theta))
end
normal_density(grid, m, s) = make_density(grid, normpdf.(m, s, collect(grid)))

# ---------------------------------------------------------------------
# 7. GPV from an estimated distribution of log baseline bids (f)
# ---------------------------------------------------------------------
# G_A(a) = F_X(log a),  g_A(a) = f_X(log a)/a,  v(a) = a + G/((N-1) g) on an interior grid
function gpv_from_density(d; N = 3, trim = 0.05, fmin = 1e-2, stride = 4)
    a = exp.(d.x); G = d.F; g = d.f ./ a
    keep = findall((G .>= trim) .& (G .<= 1 - trim) .& (g .> fmin))
    keep = keep[1:stride:end]
    a, G, g = a[keep], G[keep], g[keep]
    v = a .+ G ./ ((N - 1) .* g)
    dvda = similar(v)
    for i in eachindex(v)
        lo = max(i - 1, 1); hi = min(i + 1, length(v))
        dvda[i] = (v[hi] - v[lo]) / (a[hi] - a[lo])
    end
    fv = ifelse.(dvda .> 0, g ./ dvda, NaN)
    return (; a, v, F = G, f = fv, increasing = all(diff(v) .> 0),
              n_bad = count(<=(0), diff(v)), n = length(v), trim, range = (v[1], v[end]))
end

# ---------------------------------------------------------------------
# 8. Plot / table helpers
# ---------------------------------------------------------------------
const PAL = (truth = "#222222", blue = "#0072B2", orange = "#D55E00", green = "#009E73",
             pink = "#CC79A7", gold = "#E69F00", sky = "#56B4E9", grey = "#8C8C8C", purple = "#6A3D9A")
const CYCLE = [PAL.blue, PAL.orange, PAL.green, PAL.pink, PAL.gold, PAL.sky, PAL.purple]

default(fontfamily = "sans-serif", framestyle = :box, grid = true, gridalpha = 0.15,
        size = (460, 320), legendfontsize = 8, guidefontsize = 10, tickfontsize = 9,
        foreground_color_legend = nothing, background_color_legend = RGBA(1, 1, 1, 0.85),
        dpi = 300, margin = 2Plots.mm)

series(x, y, label, color; ls = :solid, lw = 2.0) = (; x, y, label, color, ls, lw)

# a figure without title (titles/captions are set in LaTeX)
function curveplot(path, curves; xlabel = "", ylabel = "", legend = :best, xlims = :auto, ylims = :auto, yscale = :identity)
    p = plot(; xlabel, ylabel, legend, xlims, ylims, yscale)
    for c in curves
        plot!(p, c.x, c.y; label = c.label, color = c.color, linestyle = c.ls, linewidth = c.lw)
    end
    savefig(p, path)
    return p
end

fmt(x; d = 3) = x isa AbstractString ? x : (x isa Integer ? string(x) : @sprintf("%.*f", d, x))

# booktabs tabular written to `path`; returns a DataFrame for display in the notebook
function write_table(path, header, rows; align = nothing)
    ncol = length(header)
    align === nothing && (align = "l" * "c"^(ncol - 1))
    open(path, "w") do io
        println(io, "\\begin{tabular}{$align}\n\\toprule")
        println(io, join(header, " & "), " \\\\\n\\midrule")
        for r in rows
            println(io, join(r, " & "), " \\\\")
        end
        println(io, "\\bottomrule\n\\end{tabular}")
    end
    return DataFrame([[strip_tex(String(string(r[j]))) for r in rows] for j in 1:ncol],
                     [strip_tex(String(string(h))) for h in header]; makeunique = true)
end
strip_tex(s) = replace(s, "\$" => "", "\\" => "")
