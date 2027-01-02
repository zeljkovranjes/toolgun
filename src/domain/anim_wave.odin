package domain

import "core:math"

// A smooth layer over a whole clip at once: the least movement, without a
// jerk, that keeps a list of rules. Rules kept frame by frame tremble, for
// each frame finds its own way out; here one that holds on a few frames bends
// the frames around it along.
//
// The matrix has numbers only near its diagonal, so the work grows with the
// length of the clip and not with its square.

// One rule: what it sees of the layer on the frame before, its own and the
// next has to come to goal at least, or exactly.
Anim_Wave_Rule :: struct {
	frame:  int,
	see:    [3][3]f64,
	goal:   f64,
	// How much a break of it counts beside moving at all.
	weight: f64,
	exact:  bool,
}

// Solves for frames frames; round is how many of them make one turn of a
// loop, 0 for a clip with two ends. slow is the time in frames under which
// the layer does not change.
anim_wave :: proc(frames, round: int, slow: f64, rules: []Anim_Wave_Rule, allocator := context.allocator) -> [][3]f32 {
	loop := round > 0
	count := loop ? round : frames
	// A ring is folded flat, its two halves side by side, so that its last
	// frame is next to its first in the matrix too.
	band := (loop ? 6 : 3) * 3 + 2
	n := count * 3
	place :: proc(f, count: int, loop: bool) -> int {
		if !loop {
			return f
		}
		on := (f + count) % count
		return on < (count + 1) / 2 ? 2 * on : 2 * (count - on) - 1
	}
	// Row i holds its numbers from column i - band to i.
	base := make([]f64, n * (band + 1), context.temp_allocator)
	add :: proc(m: []f64, band, i, j: int, v: f64) {
		if i >= j {
			m[i * (band + 1) + j - i + band] += v
		}
	}
	// Speed, bend and jerk are held down in just the shares at which the layer
	// never swings past where it goes: (1 + t2 w2) to the third.
	smooth := [3][4]f64 {
		math.sqrt(f64(3)) * slow * [4]f64{-1, 1, 0, 0},
		math.sqrt(f64(3)) * slow * slow * [4]f64{1, -2, 1, 0},
		slow * slow * slow * [4]f64{-1, 3, -3, 1},
	}
	for f in 0 ..< count {
		for axis in 0 ..< 3 {
			i := place(f, count, loop) * 3 + axis
			add(base, band, i, i, 1)
		}
		for &line, order in smooth {
			if !loop && f + order + 1 >= count {
				continue
			}
			for a, p in line[:order + 2] {
				for b, q in line[:order + 2] {
					for axis in 0 ..< 3 {
						add(base, band, place(f + p, count, loop) * 3 + axis, place(f + q, count, loop) * 3 + axis, a * b)
					}
				}
			}
		}
	}
	sees :: proc(rule: Anim_Wave_Rule, x: []f64, count: int, loop: bool) -> (sum: f64) {
		for see, k in rule.see {
			f := rule.frame + k - 1
			if see == {} {
				continue
			}
			at := place(f, count, loop) * 3
			sum += see.x * x[at] + see.y * x[at + 1] + see.z * x[at + 2]
		}
		return
	}
	// What a layer costs: its own movement, and the rules it breaks.
	cost :: proc(x: []f64, rules: []Anim_Wave_Rule, smooth: [3][4]f64, count: int, loop: bool) -> (sum: f64) {
		for v in x {
			sum += v * v
		}
		smooth := smooth
		for &line, order in smooth {
			for f in 0 ..< (loop ? count : count - order - 1) {
				for axis in 0 ..< 3 {
					d: f64
					for a, p in line[:order + 2] {
						d += a * x[place(f + p, count, loop) * 3 + axis]
					}
					sum += d * d
				}
			}
		}
		for rule in rules {
			if short := rule.goal - sees(rule, x, count, loop); short > 0 || rule.exact {
				sum += rule.weight * rule.weight * short * short
			}
		}
		return
	}

	x := make([]f64, n, context.temp_allocator)
	next := make([]f64, n, context.temp_allocator)
	trial := make([]f64, n, context.temp_allocator)
	m := make([]f64, len(base), context.temp_allocator)
	now := cost(x, rules, smooth, count, loop)
	for _ in 0 ..< 40 {
		// The best layer if just the rules broken now counted.
		copy(m, base)
		for &v in next {
			v = 0
		}
		for rule in rules {
			if !rule.exact && sees(rule, x, count, loop) >= rule.goal {
				continue
			}
			w := rule.weight * rule.weight
			for a, p in rule.see {
				if a == {} {
					continue
				}
				i := place(rule.frame + p - 1, count, loop) * 3
				for u, r in a {
					next[i + r] += w * u * rule.goal
				}
				for b, q in rule.see {
					if b == {} {
						continue
					}
					j := place(rule.frame + q - 1, count, loop) * 3
					for u, r in a {
						for v, c in b {
							add(m, band, i + r, j + c, w * u * v)
						}
					}
				}
			}
		}
		band_solve(m, band, next)
		// On the way there other rules may break: as far as it gets better.
		step, better := f64(1), false
		for _ in 0 ..< 12 {
			for &v, i in trial {
				v = x[i] + step * (next[i] - x[i])
			}
			if c := cost(trial, rules, smooth, count, loop); c < now * (1 - 1e-7) {
				now, better = c, true
				break
			}
			step *= .5
		}
		if !better {
			break
		}
		x, trial = trial, x
	}
	out := make([][3]f32, frames, allocator)
	for &v, f in out {
		at := place(f, count, loop) * 3
		v = {f32(x[at]), f32(x[at + 1]), f32(x[at + 2])}
	}
	return out
}

// Solves m x = b for a matrix with its numbers near the diagonal (Cholesky);
// b becomes x, and m its root.
@(private = "file")
band_solve :: proc(m: []f64, band: int, b: []f64) {
	n, wide := len(b), band + 1
	for i in 0 ..< n {
		first := max(i - band, 0)
		row := m[i * wide:][:wide]
		for j in first ..= i {
			other := m[j * wide:][:wide]
			v := row[j - i + band]
			for k in max(first, j - band) ..< j {
				v -= row[k - i + band] * other[k - j + band]
			}
			if i == j {
				row[band] = math.sqrt(max(v, 1e-18))
			} else {
				row[j - i + band] = v / other[band]
			}
		}
		for k in first ..< i {
			b[i] -= row[k - i + band] * b[k]
		}
		b[i] /= row[band]
	}
	for i := n - 1; i >= 0; i -= 1 {
		row := m[i * wide:][:wide]
		b[i] /= row[band]
		for k in max(i - band, 0) ..< i {
			b[k] -= row[k - i + band] * b[i]
		}
	}
}
