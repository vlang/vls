// Copyright (c) 2025 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by a GPL license that can be found in the LICENSE file.
module main

// Stage 4: LSP encoding. Position-encoding conversion and the delta encoding
// the SemanticTokens protocol requires.

// convert_tokens_to_encoding rewrites each token's byte-based `start`/`length`
// into the client's negotiated position encoding, so semantic-token positions
// are consistent with the advertised encoding for non-ASCII lines (P2-01).
fn convert_tokens_to_encoding(tokens []SemToken, lines []string, enc PositionEncoding) []SemToken {
	if enc == .utf8 {
		// The tokenizer already works in byte offsets.
		return tokens
	}
	mut out := []SemToken{cap: tokens.len}
	for tok in tokens {
		if tok.line < 0 || tok.line >= lines.len {
			out << tok
			continue
		}
		line := lines[tok.line]
		enc_start := byte_to_encoded_col(line, tok.start, enc)
		enc_end := byte_to_encoded_col(line, tok.start + tok.length, enc)
		out << SemToken{
			...tok
			start:  enc_start
			length: enc_end - enc_start
		}
	}
	return out
}

// encode_semantic_tokens converts absolute-position SemTokens into the
// delta-encoded integer array required by the LSP SemanticTokens protocol.
// Tokens must already be ordered by (line, start) ascending.
fn encode_semantic_tokens(raw_tokens []SemToken) []int {
	mut result := []int{}
	mut prev_line := 0
	mut prev_char := 0
	for tok in raw_tokens {
		delta_line := tok.line - prev_line
		delta_char := if tok.line == prev_line { tok.start - prev_char } else { tok.start }
		result << delta_line
		result << delta_char
		result << tok.length
		result << tok.type_idx
		result << tok.mod_bits
		prev_line = tok.line
		prev_char = tok.start
	}
	return result
}
