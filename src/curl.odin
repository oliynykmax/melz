package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"

foreign import libcurl "system:curl"

// Global turn cancellation flag (set by Ctrl+C / SIGINT during an active turn)
g_cancel_turn: bool

set_turn_cancelled :: proc(v: bool) {
	sync.atomic_store(&g_cancel_turn, v)
}

is_turn_cancelled :: proc() -> bool {
	return sync.atomic_load(&g_cancel_turn)
}

CURL :: distinct rawptr

CURLcode :: enum c.int {
	OK                  = 0,
	OPERATION_TIMEDOUT  = 28,
	ABORTED_BY_CALLBACK = 42,
}

CURLoption :: enum c.int {
	WRITEDATA        = 10001, // CURLOPTTYPE_CBPOINT + 1
	URL              = 10002, // CURLOPTTYPE_STRINGPOINT + 2
	WRITEFUNCTION    = 20011, // CURLOPTTYPE_FUNCTIONPOINT + 11
	TIMEOUT          = 13,    // CURLOPTTYPE_LONG + 13
	POSTFIELDS       = 10015, // CURLOPTTYPE_OBJECTPOINT + 15
	LOW_SPEED_LIMIT  = 19,    // CURLOPTTYPE_LONG + 19
	LOW_SPEED_TIME   = 20,    // CURLOPTTYPE_LONG + 20
	HTTPHEADER       = 10023, // CURLOPTTYPE_SLISTPOINT + 23
	NOPROGRESS       = 43,    // CURLOPTTYPE_LONG + 43
	XFERINFODATA     = 10057, // CURLOPTTYPE_OBJECTPOINT + 57
	POSTFIELDSIZE    = 60,    // CURLOPTTYPE_LONG + 60
	XFERINFOFUNCTION = 20219, // CURLOPTTYPE_FUNCTIONPOINT + 219
}

CURLINFO :: enum c.int {
	RESPONSE_CODE = 0x200002, // CURLINFO_LONG + 2
}

curl_slist :: struct {
	data: cstring,
	next: ^curl_slist,
}

@(default_calling_convention = "c")
foreign libcurl {
	curl_global_init    :: proc(flags: c.long) -> CURLcode ---
	curl_global_cleanup :: proc() ---
	curl_easy_init      :: proc() -> CURL ---
	curl_easy_cleanup   :: proc(handle: CURL) ---
	curl_easy_setopt    :: proc(handle: CURL, option: CURLoption, #c_vararg args: ..any) -> CURLcode ---
	curl_easy_perform   :: proc(handle: CURL) -> CURLcode ---
	curl_easy_getinfo   :: proc(handle: CURL, info: CURLINFO, #c_vararg args: ..any) -> CURLcode ---
	curl_easy_strerror  :: proc(code: CURLcode) -> cstring ---
	curl_slist_append   :: proc(list: ^curl_slist, str: cstring) -> ^curl_slist ---
	curl_slist_free_all :: proc(list: ^curl_slist) ---
}

CURL_GLOBAL_DEFAULT :: 3

Http_Response :: struct {
	status:    c.long,
	body:      string,
	err:       string,
	cancelled: bool,
	transient: bool,
}

SSE_Line_Proc :: proc(line: string, userdata: rawptr)

@(private = "file")
Write_Ctx :: struct {
	buf:       ^strings.Builder,
	line_buf:  strings.Builder,
	on_line:   SSE_Line_Proc,
	userdata:  rawptr,
	ctx:       runtime.Context,
	streaming: bool,
}

@(private = "file")
write_cb :: proc "c" (
	ptr: rawptr,
	size: c.size_t,
	nmemb: c.size_t,
	userdata: rawptr,
) -> c.size_t {
	total := size * nmemb
	if total == 0 || userdata == nil {
		return 0
	}
	wctx := cast(^Write_Ctx)userdata
	context = wctx.ctx
	if is_turn_cancelled() {
		return 0 // aborts curl transfer immediately
	}
	bytes := ([^]byte)(ptr)[:total]

	if !wctx.streaming {
		strings.write_bytes(wctx.buf, bytes)
		return total
	}

	// Always accumulate raw response too (needed if HTTP status != 200 for error reporting)
	strings.write_bytes(wctx.buf, bytes)

	// Split into SSE lines and dispatch live
	for b in bytes {
		if b == '\n' {
			line := strings.trim_right(strings.to_string(wctx.line_buf), "\r")
			if wctx.on_line != nil {
				wctx.on_line(line, wctx.userdata)
			}
			strings.builder_reset(&wctx.line_buf)
		} else {
			strings.write_byte(&wctx.line_buf, b)
		}
	}
	return total
}

@(private = "file")
xferinfo_cb :: proc "c" (
	clientp: rawptr,
	dltotal: i64,
	dlnow: i64,
	ultotal: i64,
	ulnow: i64,
) -> c.int {
	_ = clientp; _ = dltotal; _ = dlnow; _ = ultotal; _ = ulnow
	if sync.atomic_load(&g_cancel_turn) {
		return 1 // non-zero aborts curl_easy_perform with CURLE_ABORTED_BY_CALLBACK
	}
	return 0
}

http_init :: proc() {
	curl_global_init(CURL_GLOBAL_DEFAULT)
}

http_shutdown :: proc() {
	curl_global_cleanup()
}

http_post_json_stream :: proc(
	url: string,
	api_key: string,
	json_body: string,
	on_line: SSE_Line_Proc,
	userdata: rawptr,
	low_speed_secs: c.long = 30,
	allocator := context.allocator,
) -> Http_Response {
	return http_post_json_impl(url, api_key, json_body, true, on_line, userdata, low_speed_secs, allocator)
}

@(private = "file")
http_post_json_impl :: proc(
	url: string,
	api_key: string,
	json_body: string,
	streaming: bool,
	on_line: SSE_Line_Proc,
	userdata: rawptr,
	low_speed_secs: c.long,
	allocator := context.allocator,
) -> Http_Response {
	handle := curl_easy_init()
	if handle == nil {
		return Http_Response{err = strings.clone("curl_easy_init failed", allocator)}
	}
	defer curl_easy_cleanup(handle)

	url_c := strings.clone_to_cstring(url, context.temp_allocator)
	auth_str := fmt.tprintf("Authorization: Bearer %s", api_key)
	auth_c := strings.clone_to_cstring(auth_str, context.temp_allocator)
	defer {
		raw_s := transmute([]byte)auth_str
		mem.zero(raw_data(raw_s), len(raw_s))
		raw_c := ([^]byte)(auth_c)[:len(auth_str)]
		mem.zero(raw_data(raw_c), len(raw_c))
	}

	headers: ^curl_slist = nil
	headers = curl_slist_append(headers, "Content-Type: application/json")
	if streaming {
		headers = curl_slist_append(headers, "Accept: text/event-stream")
	}
	if len(api_key) > 0 {
		headers = curl_slist_append(headers, auth_c)
	}
	defer curl_slist_free_all(headers)

	resp_buf := strings.builder_make(allocator)
	wctx := Write_Ctx{
		buf       = &resp_buf,
		line_buf  = strings.builder_make(context.temp_allocator),
		on_line   = on_line,
		userdata  = userdata,
		ctx       = context,
		streaming = streaming,
	}

	curl_easy_setopt(handle, .URL, url_c)
	curl_easy_setopt(handle, .HTTPHEADER, headers)
	curl_easy_setopt(handle, .POSTFIELDS, raw_data(json_body))
	curl_easy_setopt(handle, .POSTFIELDSIZE, c.long(len(json_body)))
	curl_easy_setopt(handle, .WRITEFUNCTION, write_cb)
	curl_easy_setopt(handle, .WRITEDATA, &wctx)
	// Replace fixed 180s timeout cliff with low-speed stall detection (1 B/s for low_speed_secs)
	curl_easy_setopt(handle, .LOW_SPEED_LIMIT, c.long(1))
	curl_easy_setopt(handle, .LOW_SPEED_TIME, low_speed_secs)
	curl_easy_setopt(handle, .NOPROGRESS, c.long(0))
	curl_easy_setopt(handle, .XFERINFOFUNCTION, xferinfo_cb)
	curl_easy_setopt(handle, .XFERINFODATA, nil)

	code := curl_easy_perform(handle)

	// Flush any trailing line without newline
	if streaming && strings.builder_len(wctx.line_buf) > 0 && on_line != nil && !is_turn_cancelled() {
		on_line(strings.trim_right(strings.to_string(wctx.line_buf), "\r"), userdata)
	}

	if is_turn_cancelled() || code == .ABORTED_BY_CALLBACK {
		strings.builder_destroy(&resp_buf)
		return Http_Response{cancelled = true, err = strings.clone("Cancelled by user (Ctrl+C)", allocator)}
	}

	if code != .OK {
		err_str := string(curl_easy_strerror(code))
		strings.builder_destroy(&resp_buf)
		return Http_Response{
			err       = fmt.aprintf("curl error (%d): %s", int(code), err_str, allocator = allocator),
			transient = true,
		}
	}

	status: c.long = 0
	curl_easy_getinfo(handle, .RESPONSE_CODE, &status)
	is_transient := status == 408 || status == 429 || (status >= 500 && status <= 599)

	return Http_Response{
		status    = status,
		body      = strings.to_string(resp_buf),
		transient = is_transient,
	}
}
