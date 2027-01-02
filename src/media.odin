package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

PASTE_COLLAPSE_MIN_LINES :: 4
PASTE_COLLAPSE_MIN_CHARS :: 300
MAX_IMAGE_BYTES          :: 20 * 1024 * 1024 // 20 MiB

Image_Attachment :: struct {
	path:      string,
	mime_type: string,
	label:     string,
}

Paste_Blob :: struct {
	token: string,
	raw:   string,
}

Queued_Prompt :: struct {
	display: string,             // collapsed text shown in transcript / history
	text:    string,             // expanded text sent to the model
	images:  []Image_Attachment, // attached pictures for this prompt
}

images_cache_dir :: proc(allocator := context.temp_allocator) -> string {
	if xdg := os.get_env("XDG_CACHE_HOME", context.temp_allocator); len(xdg) > 0 {
		p, _ := filepath.join({xdg, "melz", "images"}, allocator)
		return p
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do home = "/tmp"
	p, _ := filepath.join({home, ".cache", "melz", "images"}, allocator)
	return p
}

image_mime_for_path :: proc(path: string) -> (mime: string, ok: bool) {
	low := strings.to_lower(path, context.temp_allocator)
	if strings.has_suffix(low, ".png")  do return "image/png", true
	if strings.has_suffix(low, ".jpg")  do return "image/jpeg", true
	if strings.has_suffix(low, ".jpeg") do return "image/jpeg", true
	if strings.has_suffix(low, ".webp") do return "image/webp", true
	if strings.has_suffix(low, ".gif")  do return "image/gif", true
	return "", false
}

// clean_pasted_path normalizes drag-and-dropped terminal paths (strips quotes, file://, @, backslash-escaped spaces, %20, expands ~/).
clean_pasted_path :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""
	if strings.contains_rune(s, '\n') do return ""

	if len(s) >= 2 && ((s[0] == '\'' && s[len(s) - 1] == '\'') || (s[0] == '"' && s[len(s) - 1] == '"')) {
		s = s[1 : len(s) - 1]
	}
	if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
	}
	if strings.has_prefix(s, "@") && len(s) > 1 {
		s = s[1:]
	}

	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 1
			strings.write_byte(&b, s[i])
		} else if s[i] == '%' && i + 2 < len(s) && s[i + 1] == '2' && s[i + 2] == '0' {
			strings.write_byte(&b, ' ')
			i += 2
		} else {
			strings.write_byte(&b, s[i])
		}
	}
	unescaped := strings.to_string(b)
	return expand_project_path(unescaped, allocator)
}

// load_image_attachment validates a local image file and returns an Image_Attachment metadata record.
load_image_attachment :: proc(raw_path: string, allocator := context.allocator) -> (att: Image_Attachment, err_msg: string) {
	cleaned := clean_pasted_path(raw_path, context.temp_allocator)
	if len(cleaned) == 0 {
		return {}, strings.clone("empty image path", allocator)
	}
	mime, ok_mime := image_mime_for_path(cleaned)
	if !ok_mime {
		return {}, fmt.aprintf("unsupported image format: %s (supported: png, jpg, jpeg, webp, gif)", cleaned, allocator = allocator)
	}
	if !os.exists(cleaned) {
		return {}, fmt.aprintf("image file not found: %s", cleaned, allocator = allocator)
	}
	info, serr := os.stat(cleaned, context.temp_allocator)
	if serr != nil {
		return {}, fmt.aprintf("could not stat image %s: %v", cleaned, serr, allocator = allocator)
	}
	if info.size <= 0 {
		return {}, fmt.aprintf("image file is empty: %s", cleaned, allocator = allocator)
	}
	if info.size > MAX_IMAGE_BYTES {
		return {}, fmt.aprintf("image too large (%d MB; max 20 MB): %s", info.size / (1024 * 1024), cleaned, allocator = allocator)
	}
	return Image_Attachment{
		path      = strings.clone(cleaned, allocator),
		mime_type = strings.clone(mime, allocator),
		label     = strings.clone(filepath.base(cleaned), allocator),
	}, ""
}

// image_to_data_url reads an attached image from disk and encodes it as an OpenAI-compatible data URL.
image_to_data_url :: proc(att: Image_Attachment, allocator := context.temp_allocator) -> (string, bool) {
	data, err := os.read_entire_file(att.path, context.temp_allocator)
	if err != nil || len(data) == 0 || len(data) > MAX_IMAGE_BYTES do return "", false
	mime := len(att.mime_type) > 0 ? att.mime_type : "image/png"
	b64 := base64.encode(data, base64.ENC_TABLE, context.temp_allocator)
	return fmt.aprintf("data:%s;base64,%s", mime, b64, allocator = allocator), true
}

@(private = "file")
try_read_clipboard_image_cmd :: proc(cmd: []string, allocator := context.temp_allocator) -> ([]byte, bool) {
	state, stdout, _, err := os.process_exec({command = cmd}, allocator)
	if err != nil || state.exit_code != 0 || len(stdout) < 16 do return nil, false
	return stdout, true
}

// read_clipboard_image grabs an image from Wayland (wl-paste) or X11 (xclip) clipboard and saves it to cache.
read_clipboard_image :: proc(allocator := context.allocator) -> (att: Image_Attachment, err_msg: string) {
	data: []byte
	ext := "png"
	mime := "image/png"

	if d, ok := try_read_clipboard_image_cmd({"wl-paste", "--no-newline", "--type", "image/png"}); ok {
		data = d
	} else if d2, ok2 := try_read_clipboard_image_cmd({"wl-paste", "--no-newline", "--type", "image/jpeg"}); ok2 {
		data = d2
		ext = "jpg"
		mime = "image/jpeg"
	} else if d3, ok3 := try_read_clipboard_image_cmd({"xclip", "-selection", "clipboard", "-t", "image/png", "-o"}); ok3 {
		data = d3
	} else if d4, ok4 := try_read_clipboard_image_cmd({"xclip", "-selection", "clipboard", "-t", "image/jpeg", "-o"}); ok4 {
		data = d4
		ext = "jpg"
		mime = "image/jpeg"
	} else {
		return {}, strings.clone("no image in clipboard (requires wl-paste or xclip with a copied image)", allocator)
	}

	if len(data) > MAX_IMAGE_BYTES {
		return {}, strings.clone("clipboard image exceeds 20 MB limit", allocator)
	}

	dir := images_cache_dir(context.temp_allocator)
	os.make_directory_all(dir)
	fname := fmt.tprintf("clip-%d.%s", time.to_unix_nanoseconds(time.now()) / 1_000_000, ext)
	full, _ := filepath.join({dir, fname}, context.temp_allocator)
	if werr := os.write_entire_file(full, data); werr != nil {
		return {}, fmt.aprintf("failed saving clipboard image: %v", werr, allocator = allocator)
	}
	return Image_Attachment{
		path      = strings.clone(full, allocator),
		mime_type = strings.clone(mime, allocator),
		label     = strings.clone(fname, allocator),
	}, ""
}

// should_collapse_paste decides whether a pasted string should collapse into a compact placeholder chip.
should_collapse_paste :: proc(raw: string, seq: int, allocator := context.temp_allocator) -> (collapse: bool, token: string) {
	if len(raw) == 0 do return false, ""
	lines := strings.count(raw, "\n") + 1
	if lines >= PASTE_COLLAPSE_MIN_LINES {
		return true, fmt.aprintf("[Pasted text #%d · %d lines]", seq, lines, allocator = allocator)
	}
	if len(raw) >= PASTE_COLLAPSE_MIN_CHARS {
		return true, fmt.aprintf("[Pasted text #%d · %d chars]", seq, len(raw), allocator = allocator)
	}
	return false, ""
}

// expand_paste_tokens replaces all [Pasted text #N · ...] tokens in `display` with their original raw contents.
expand_paste_tokens :: proc(display: string, pastes: []Paste_Blob, allocator := context.allocator) -> string {
	if len(pastes) == 0 do return strings.clone(display, allocator)
	cur := display
	for p in pastes {
		if strings.contains(cur, p.token) {
			next, _ := strings.replace_all(cur, p.token, p.raw, context.temp_allocator)
			cur = next
		}
	}
	return strings.clone(cur, allocator)
}

clone_image_attachments :: proc(images: []Image_Attachment, allocator := context.allocator) -> []Image_Attachment {
	if len(images) == 0 do return nil
	out := make([]Image_Attachment, len(images), allocator)
	for img, i in images {
		out[i] = Image_Attachment{
			path      = strings.clone(img.path, allocator),
			mime_type = strings.clone(img.mime_type, allocator),
			label     = strings.clone(img.label, allocator),
		}
	}
	return out
}

delete_image_attachments :: proc(images: []Image_Attachment) {
	for img in images {
		delete(img.path)
		delete(img.mime_type)
		delete(img.label)
	}
	delete(images)
}

// extract_inline_images detects @/path/to/img.png or existing image paths written directly in a prompt.
extract_inline_images :: proc(text: string, existing: []Image_Attachment, allocator := context.allocator) -> []Image_Attachment {
	out := make([dynamic]Image_Attachment, 0, len(existing) + 2, allocator)
	for img in existing {
		append(&out, Image_Attachment{
			path      = strings.clone(img.path, allocator),
			mime_type = strings.clone(img.mime_type, allocator),
			label     = strings.clone(img.label, allocator),
		})
	}

	fields := strings.fields(text, context.temp_allocator)
	for f in fields {
		cand := strings.trim(f, ",.;:()[]")
		if len(cand) < 5 do continue
		if _, ok_m := image_mime_for_path(cand); !ok_m do continue
		att, err := load_image_attachment(cand, allocator)
		if len(err) > 0 {
			delete(err, allocator)
			continue
		}
		dup := false
		for ex in out {
			if ex.path == att.path {
				dup = true
				break
			}
		}
		if dup {
			delete(att.path, allocator)
			delete(att.mime_type, allocator)
			delete(att.label, allocator)
		} else {
			append(&out, att)
		}
	}
	return out[:]
}

write_images_json :: proc(b: ^strings.Builder, images: []Image_Attachment) {
	strings.write_byte(b, '[')
	for img, i in images {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, `{"path":`)
		write_json_string(b, img.path)
		strings.write_string(b, `,"mime_type":`)
		write_json_string(b, img.mime_type)
		strings.write_string(b, `,"label":`)
		write_json_string(b, img.label)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}

parse_images_json_array :: proc(arr: json.Array, allocator := context.allocator) -> []Image_Attachment {
	if len(arr) == 0 do return nil
	out := make([dynamic]Image_Attachment, 0, len(arr), allocator)
	for item in arr {
		obj, ok := item.(json.Object)
		if !ok do continue
		path, ok_p := json_str(obj, "path")
		if !ok_p || len(path) == 0 do continue
		mime, ok_m := json_str(obj, "mime_type")
		if !ok_m || len(mime) == 0 {
			guessed, _ := image_mime_for_path(path)
			mime = len(guessed) > 0 ? guessed : "image/png"
		}
		label, ok_l := json_str(obj, "label")
		if !ok_l || len(label) == 0 do label = filepath.base(path)
		append(&out, Image_Attachment{
			path      = strings.clone(path, allocator),
			mime_type = strings.clone(mime, allocator),
			label     = strings.clone(label, allocator),
		})
	}
	if len(out) == 0 {
		delete(out)
		return nil
	}
	return out[:]
}
