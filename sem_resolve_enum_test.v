module main

import os

// Regression test for the sem-tok classification bug reported against
// dreamer-lib/miniaudio/device.v: enum values whose enums are declared in a
// SIBLING FILE of the same module (miniaudio.c.v) were highlighted as `field`
// instead of `enumMember`.
//
// device.v uses bare shorthand enum values (`.playback`, `.capture`, `.u8`,
// `.success`) with no explicit type prefix. The enums that own them
// (ma_device_type, ma_format, ma_result) are declared in miniaudio.c.v, so the
// current file's FileFacts (and thus its module table) cannot answer them. The
// resolver must consult the cross-file enum-owner/enum-members maps folded from
// the sibling entry in resolve_local's app resolve context.

const resm_enum_miniaudio_c = 'module miniaudio

pub type Result = ma_result
pub type DeviceType = ma_device_type

enum ma_result {
	success
	error
}

enum ma_device_type {
	playback
	capture
}

enum ma_format {
	u8
	s16
	f32
}

pub struct MADevice {
pub mut:
	type ma_device_type
}
'

const resm_enum_device = 'module miniaudio

pub struct Device {
	MADevice
}

pub fn (d &Device) run() ! {
	result := C.ma_device_init()
	if result != .success {
		return
	}
	match d.type {
		.playback {}
		.capture {}
		else {}
	}
	format := ma_format.u8
	match format {
		.u8 {}
		.s16 {}
		else {}
	}
}
'

fn resm_enum_word(t SemToken, content string) string {
	lines := content.split_into_lines()
	if t.line < 0 || t.line >= lines.len || t.length <= 0 {
		return ''
	}
	line := lines[t.line]
	end := t.start + t.length
	if t.start < 0 || end > line.len {
		return ''
	}
	return line[t.start..end]
}

fn test_sem_tok_cross_file_enum_value_classification() {
	root := os.join_path(os.temp_dir(), 'vls_resm_enum_${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	os.write_file(os.join_path(root, 'v.mod'), "Module { name: 'resm' }\n") or { panic(err) }
	mut app := &App{
		text:       ''
		open_files: map[string]string{}
	}
	c_uri := path_to_uri(os.join_path(root, 'miniaudio_c.v'))
	os.write_file(os.join_path(root, 'miniaudio_c.v'), resm_enum_miniaudio_c) or { panic(err) }
	app.symbol_index[c_uri] = build_index_entry(resm_enum_miniaudio_c, app.position_encoding,
		resm_enum_miniaudio_c.hash())

	content := resm_enum_device
	device_uri := path_to_uri(os.join_path(root, 'device.v'))
	os.write_file(os.join_path(root, 'device.v'), content) or { panic(err) }
	s := stage12_for(content)
	tokens := resolve_local(mut app, device_uri, content, 'full', &s)

	mut by_word := map[string]int{}
	for t in tokens {
		w := resm_enum_word(t, content)
		if w != '' && t.type_idx == sem_tok_enum_member {
			by_word[w] = t.type_idx
		}
	}
	// `success` resolves via the bare-shorthand owner; `playback`/`capture`
	// via the multi-line match subject; `u8` via a match subject; the qualified
	// `ma_format.u8` in the source resolves `u8` as enumMember through the
	// owner's members. Every word must land on sem_tok_enum_member (never field).
	for name in ['success', 'playback', 'capture', 'u8'] {
		assert name in by_word, '${name} should classify as enumMember, missing'
	}
}
