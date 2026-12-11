# Lennard-Jones potential

A short note to try the page view. Press `i` on any block and its source
opens; leave insert mode and it is typeset again. Inline math such as
$V(r) \to 0$ as $r \to \infty$ sits in the text, and **bold**, *italic* and
`code` look the way they should.

## The model

The pair energy between two atoms separated by $r$ is

$$
V(r) = 4\varepsilon \left[ \left(\frac{\sigma}{r}\right)^{12} - \left(\frac{\sigma}{r}\right)^{6} \right]
$$

and its minimum lies at $r_\mathrm{min} = 2^{1/6}\sigma$, where $V = -\varepsilon$.
The force follows from the derivative:

$$
\begin{aligned}
F(r) &= -\frac{\mathrm{d}V}{\mathrm{d}r} \\
     &= \frac{24\varepsilon}{r}\left[ 2\left(\frac{\sigma}{r}\right)^{12} - \left(\frac{\sigma}{r}\right)^{6} \right]
\end{aligned}
$$

## Parameters

| Element | $\varepsilon$ (meV) | $\sigma$ (Å) | Source      |
|:--------|--------------------:|-------------:|:------------|
| Ar      |               10.34 |        3.405 | experiment  |
| Kr      |               14.22 |        3.650 | experiment  |
| Xe      |               19.05 |        4.100 | fitted      |

![Two Lennard-Jones curves with different well depths.](lj.png){width=60%}

## Notes

- The $r^{-12}$ term is a convenient stand-in for Pauli repulsion.
- The $r^{-6}$ term is the London dispersion attraction.
- 中文也可以正常排版:势阱深度为 $\varepsilon$,平衡距离为 $2^{1/6}\sigma$。

> Cut the potential at $r_c = 2.5\sigma$ and shift it so that $V(r_c) = 0$.

```python
def lj(r, eps=1.0, sigma=1.0):
    return 4 * eps * ((sigma / r) ** 12 - (sigma / r) ** 6)
```
