package analyzer

// unionFind is a disjoint-set forest over ids, with path compression. An id
// it has not seen is a set of its own.
type unionFind map[string]string

// find is the root of x's set.
func (u unionFind) find(x string) string {
	p, ok := u[x]
	if !ok {
		u[x] = x
		return x
	}
	if p != x {
		u[x] = u.find(p)
	}
	return u[x]
}

// union joins the sets of a and b under b's root.
func (u unionFind) union(a, b string) {
	if ra, rb := u.find(a), u.find(b); ra != rb {
		u[ra] = rb
	}
}
