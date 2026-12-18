module main

// The masker hides strings and comments while keeping every byte position:
// code that indexes into the masked text relies on both properties.

fn test_source_mask_hides_strings_and_comments() {
	source := 'a := "hello" // world'
	masked := source_mask(source)
	assert masked.len == source.len, 'positions stay put'
	assert masked.contains('a :='), 'code stays'
	assert !masked.contains('hello'), 'string text is masked'
	assert !masked.contains('world'), 'comment text is masked'
}

fn test_source_mask_keeps_interpolated_code() {
	masked := source_mask('fn f() { s := "\${x}" }')
	assert masked.contains('x'), 'interpolation is code'
}

fn test_source_mask_nests_block_comments() {
	// V nests block comments, so the inner `*/` does not end the outer one.
	source := 'a /* x /* y */ z */ b'
	masked := source_mask(source)
	assert masked.len == source.len
	assert masked.starts_with('a '), 'code before the comment stays'
	assert masked.ends_with(' b'), 'code after the nested comment stays'
	assert !masked.contains('z'), 'the inner close does not end the outer comment'
}

fn test_source_mask_treats_backticks_as_raw() {
	// A backslash in a backtick literal is not an escape: it must not eat the
	// closing backtick and mask the rest of the line.
	source := r'a := `\` b := 1'
	masked := source_mask(source)
	assert masked.contains('b := 1'), 'the string ends at its closing backtick'
}

fn test_source_mask_keeps_lifetimes_out_of_strings() {
	// The apostrophe of a lifetime is type syntax, not a string opener.
	source := "fn f(x &'a Foo) {\n\ty := 'str'\n}"
	masked := source_mask(source)
	assert masked.contains('&'), 'lifetime syntax stays code'
	assert !masked.contains('str'), 'the real string is masked'
}

fn test_source_mask_handles_empty_and_line_endings() {
	assert source_mask('') == ''
	source := 'a\r\nb // c\r\nd'
	masked := source_mask(source)
	assert masked.len == source.len
	assert masked.starts_with('a\r\nb '), 'the first line is untouched'
	assert masked.ends_with('d'), 'code after the comment stays'
}
