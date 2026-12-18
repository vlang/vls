module main

// source_mask returns `content` with the text of its strings and its comments
// turned into spaces, lines and positions unchanged, so that a brace in a string
// or a comment is not taken for one of the code. What a string interpolates
// with `${}` is code, and stays.
fn source_mask(content string) string {
	mut out := content.bytes()
	mut i := 0
	mut quote := u8(0)
	mut raw := false
	mut block_depth := 0
	// For each open `${`: the quote of its string, and the braces open inside it.
	mut open_quotes := []u8{}
	mut open_braces := []int{}
	for i < content.len {
		c := content[i]
		next := if i + 1 < content.len { content[i + 1] } else { u8(0) }
		if block_depth > 0 {
			if (c == `*` && next == `/`) || (c == `/` && next == `*`) {
				block_depth += if c == `/` { 1 } else { -1 }
				out[i] = ` `
				out[i + 1] = ` `
				i += 2
				continue
			}
			if c != `\n` {
				out[i] = ` `
			}
			i++
			continue
		}
		if quote != 0 {
			if !raw && c == `\\` && next != 0 {
				out[i] = ` `
				if next != `\n` {
					out[i + 1] = ` `
				}
				i += 2
				continue
			}
			if !raw && quote != `\`` && c == `$` && next == `{` {
				open_quotes << quote
				open_braces << 0
				quote = 0
				out[i] = ` `
				out[i + 1] = ` `
				i += 2
				continue
			}
			if c == quote {
				quote = 0
				raw = false
			}
			if c != `\n` {
				out[i] = ` `
			}
			i++
			continue
		}
		if c == `/` && next == `/` {
			for i < content.len && content[i] != `\n` {
				out[i] = ` `
				i++
			}
			continue
		}
		if c == `/` && next == `*` {
			block_depth = 1
			out[i] = ` `
			out[i + 1] = ` `
			i += 2
			continue
		}
		if open_quotes.len > 0 && c == `}` && open_braces.last() == 0 {
			// the end of a `${}`: back inside its string
			open_braces.pop()
			quote = open_quotes.pop()
			out[i] = ` `
			i++
			continue
		}
		if open_quotes.len > 0 && c == `{` {
			open_braces[open_braces.len - 1]++
		} else if open_quotes.len > 0 && c == `}` {
			open_braces[open_braces.len - 1]--
		}
		if c == `'` {
			// A lifetime annotation is type syntax, not a string opener:
			// masking `&'a T` as a string would also blank the braces
			// around it and corrupt the backward brace search below.
			_, life_end := lifetime_at(content, i, previous_nonspace_byte(content, i))
			if life_end > i {
				i = life_end
				continue
			}
		}
		if c == `'` || c == `"` || c == `\`` {
			quote = c
			// Backtick strings are raw rune literals, like `r'...'`.
			raw = c == 96
				|| (i > 0 && content[i - 1] == `r` && (i < 2 || !is_ident_char(content[i - 2])))
			out[i] = ` `
		}
		i++
	}
	return out.bytestr()
}
