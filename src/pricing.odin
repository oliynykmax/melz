package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

// Model_Pricing holds DeepSeek API per-1M-token rates in USD (off-peak base rates).
// Peak hours (Mon-Fri 01:00-04:00 & 06:00-10:00 UTC) apply a 2x multiplier.
Model_Pricing :: struct {
	cache_hit_per_m:  f64,
	cache_miss_per_m: f64,
	output_per_m:     f64,
}

model_pricing :: proc(model: string) -> Model_Pricing {
	lower := strings.to_lower(model, context.temp_allocator)
	if strings.contains(lower, "pro") {
		return Model_Pricing{
			cache_hit_per_m  = 0.022,
			cache_miss_per_m = 0.66,
			output_per_m     = 1.98,
		}
	}
	// Default: deepseek-flash (DeepSeek-V4.1-Flash)
	return Model_Pricing{
		cache_hit_per_m  = 0.003,
		cache_miss_per_m = 0.15,
		output_per_m     = 0.60,
	}
}

// is_peak_utc reports whether `t` falls within DeepSeek's 2x peak pricing windows
// (Monday-Friday, 01:00-04:00 UTC and 06:00-10:00 UTC).
is_peak_utc :: proc(t: time.Time) -> bool {
	wd := time.weekday(t)
	if wd == .Saturday || wd == .Sunday do return false
	hour, _, _ := time.clock_from_time(t)
	return (hour >= 1 && hour < 4) || (hour >= 6 && hour < 10)
}

calculate_usage_cost_usd :: proc(model: string, u: Usage, at: time.Time) -> f64 {
	p := model_pricing(model)
	mult := is_peak_utc(at) ? 2.0 : 1.0

	hit := u.prompt_cache_hit_tokens
	miss := u.prompt_cache_miss_tokens
	if hit == 0 && miss == 0 && u.prompt_tokens > 0 {
		miss = u.prompt_tokens
	}

	in_cost := (f64(hit) * p.cache_hit_per_m + f64(miss) * p.cache_miss_per_m) / 1_000_000.0
	out_cost := (f64(u.completion_tokens) * p.output_per_m) / 1_000_000.0
	return (in_cost + out_cost) * mult
}

// estimate_legacy_cost_usd estimates spend for older saved sessions that predate per-call cost tracking.
estimate_legacy_cost_usd :: proc(model: string, prompt_tokens, completion_tokens, cache_hit, cache_miss: int) -> f64 {
	p := model_pricing(model)
	hit := cache_hit
	miss := cache_miss
	if hit == 0 && miss == 0 && prompt_tokens > 0 {
		miss = prompt_tokens
	}
	return (f64(hit) * p.cache_hit_per_m + f64(miss) * p.cache_miss_per_m + f64(completion_tokens) * p.output_per_m) / 1_000_000.0
}

session_cost_usd :: proc(sess: Session) -> f64 {
	if sess.usage.total_cost_usd > 0 {
		return sess.usage.total_cost_usd
	}
	if sess.usage.total_prompt_tokens == 0 && sess.usage.total_completion_tokens == 0 {
		return 0
	}
	return estimate_legacy_cost_usd(
		sess.model,
		sess.usage.total_prompt_tokens,
		sess.usage.total_completion_tokens,
		sess.usage.total_cache_hit_tokens,
		sess.usage.total_cache_miss_tokens,
	)
}

format_usd :: proc(usd: f64, allocator := context.temp_allocator) -> string {
	if usd <= 0 do return "$0.00"
	if usd < 0.01 do return fmt.aprintf("$%.4f", usd, allocator = allocator)
	if usd < 1.00 do return fmt.aprintf("$%.3f", usd, allocator = allocator)
	return fmt.aprintf("$%.2f", usd, allocator = allocator)
}

fmt_commas :: proc(n: int, allocator := context.temp_allocator) -> string {
	neg := n < 0
	val := neg ? -n : n
	raw := fmt.tprintf("%d", val)
	if len(raw) <= 3 {
		return neg ? fmt.aprintf("-%s", raw, allocator = allocator) : strings.clone(raw, allocator)
	}
	b := strings.builder_make(allocator)
	if neg do strings.write_byte(&b, '-')
	lead := len(raw) % 3
	if lead == 0 do lead = 3
	strings.write_string(&b, raw[:lead])
	for i := lead; i < len(raw); i += 3 {
		strings.write_byte(&b, ',')
		strings.write_string(&b, raw[i:i + 3])
	}
	return strings.to_string(b)
}

fmt_date_utc :: proc(unix_s: i64, allocator := context.temp_allocator) -> string {
	if unix_s <= 0 do return "unknown"
	t := time.unix(unix_s, 0)
	y, m, d := time.date(t)
	return fmt.aprintf("%04d-%02d-%02d", y, int(m), d, allocator = allocator)
}

Session_Usage_Row :: struct {
	id:                string,
	title:             string,
	model:             string,
	updated_at:        i64,
	date:              string,
	api_calls:         int,
	tool_calls:        int,
	prompt_tokens:     int,
	cache_hit_tokens:  int,
	cache_miss_tokens: int,
	completion_tokens: int,
	total_tokens:      int,
	cost_usd:          f64,
	estimated:         bool,
}

All_Usage_Totals :: struct {
	sessions:          int,
	api_calls:         int,
	tool_calls:        int,
	prompt_tokens:     int,
	cache_hit_tokens:  int,
	cache_miss_tokens: int,
	completion_tokens: int,
	total_tokens:      int,
	cost_usd:          f64,
	estimated_count:   int,
}

@(private = "file")
collect_session_usage_rows :: proc(cfg: Config, allocator := context.temp_allocator) -> []Session_Usage_Row {
	dir := cfg.sessions_dir
	if len(dir) == 0 do dir = melz_path("sessions", context.temp_allocator)
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return nil

	rows := make([dynamic]Session_Usage_Row, 0, len(entries), allocator)
	for entry in entries {
		if entry.type == .Directory do continue
		if !strings.has_suffix(entry.name, ".json") do continue
		if strings.contains(entry.name, ".precompact-") do continue

		path, _ := filepath.join({dir, entry.name}, context.temp_allocator)
		data, rerr := os.read_entire_file(path, context.temp_allocator)
		if rerr != nil do continue
		parsed, perr := json.parse(data, .JSON, false, context.temp_allocator)
		if perr != .None do continue
		root, ok_r := parsed.(json.Object)
		if !ok_r do continue

		row := Session_Usage_Row{
			id         = strings.clone(entry.name[:len(entry.name) - len(".json")], allocator),
			model      = strings.clone(cfg.model, allocator),
			updated_at = time.to_unix_seconds(entry.modification_time),
		}
		if t, ok_t := json_str(root, "title"); ok_t do row.title = strings.clone(t, allocator)
		if m, ok_m := json_str(root, "model"); ok_m && len(m) > 0 do row.model = strings.clone(m, allocator)
		if ua := json_int(root, "updated_at"); ua > 0 do row.updated_at = i64(ua)
		row.date = fmt_date_utc(row.updated_at, allocator)

		if u_obj, ok_u := root["usage"].(json.Object); ok_u {
			row.api_calls         = json_int(u_obj, "api_calls")
			row.tool_calls        = json_int(u_obj, "tool_calls")
			row.prompt_tokens     = json_int(u_obj, "total_prompt_tokens")
			row.cache_hit_tokens  = json_int(u_obj, "total_cache_hit_tokens")
			row.cache_miss_tokens = json_int(u_obj, "total_cache_miss_tokens")
			row.completion_tokens = json_int(u_obj, "total_completion_tokens")
			row.total_tokens      = json_int(u_obj, "total_tokens")
			cost := json_f64(u_obj, "total_cost_usd")
			if cost > 0 {
				row.cost_usd = cost
			} else if row.prompt_tokens > 0 || row.completion_tokens > 0 {
				row.cost_usd = estimate_legacy_cost_usd(row.model, row.prompt_tokens, row.completion_tokens, row.cache_hit_tokens, row.cache_miss_tokens)
				row.estimated = true
			}
		}
		append(&rows, row)
	}

	slice.sort_by(rows[:], proc(a, b: Session_Usage_Row) -> bool {
		if a.updated_at != b.updated_at do return a.updated_at > b.updated_at
		return a.id > b.id
	})
	return rows[:]
}

@(private = "file")
fold_usage_totals :: proc(rows: []Session_Usage_Row) -> All_Usage_Totals {
	totals := All_Usage_Totals{sessions = len(rows)}
	for r in rows {
		totals.api_calls += r.api_calls
		totals.tool_calls += r.tool_calls
		totals.prompt_tokens += r.prompt_tokens
		totals.cache_hit_tokens += r.cache_hit_tokens
		totals.cache_miss_tokens += r.cache_miss_tokens
		totals.completion_tokens += r.completion_tokens
		totals.total_tokens += r.total_tokens
		totals.cost_usd += r.cost_usd
		if r.estimated do totals.estimated_count += 1
	}
	return totals
}

aggregate_all_sessions_usage :: proc(cfg: Config) -> All_Usage_Totals {
	return fold_usage_totals(collect_session_usage_rows(cfg, context.temp_allocator))
}

@(private = "file")
Daily_Bucket :: struct {
	date:              string,
	sessions:          int,
	prompt_tokens:     int,
	cache_hit_tokens:  int,
	completion_tokens: int,
	total_tokens:      int,
	cost_usd:          f64,
}

@(private = "file")
print_aligned_table :: proc(headers: []string, rows: [][]string, footer: []string, right_align: []bool) {
	ncols := len(headers)
	widths := make([]int, ncols, context.temp_allocator)
	for h, c in headers do widths[c] = visible_len(h)
	for r in rows {
		for c := 0; c < ncols && c < len(r); c += 1 {
			widths[c] = max(widths[c], visible_len(r[c]))
		}
	}
	for c := 0; c < ncols && c < len(footer); c += 1 {
		widths[c] = max(widths[c], visible_len(footer[c]))
	}

	write_row := proc(cells: []string, widths: []int, right_align: []bool, prefix_ansi: string) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "  ")
		for c := 0; c < len(widths); c += 1 {
			if c > 0 do strings.write_string(&b, "  ")
			cell := c < len(cells) ? cells[c] : ""
			pad := widths[c] - visible_len(cell)
			if pad < 0 do pad = 0
			if c < len(right_align) && right_align[c] {
				for _ in 0 ..< pad do strings.write_byte(&b, ' ')
				if len(prefix_ansi) > 0 do strings.write_string(&b, prefix_ansi)
				strings.write_string(&b, cell)
				if len(prefix_ansi) > 0 do strings.write_string(&b, C_RESET)
			} else {
				if len(prefix_ansi) > 0 do strings.write_string(&b, prefix_ansi)
				strings.write_string(&b, cell)
				if len(prefix_ansi) > 0 do strings.write_string(&b, C_RESET)
				for _ in 0 ..< pad do strings.write_byte(&b, ' ')
			}
		}
		fmt.println(strings.to_string(b))
	}

	rule_len := 0
	for w, c in widths {
		rule_len += w
		if c > 0 do rule_len += 2
	}
	rb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&rb, "  %s", C_DIM)
	for _ in 0 ..< rule_len do strings.write_string(&rb, "─")
	strings.write_string(&rb, C_RESET)
	rule := strings.to_string(rb)

	write_row(headers, widths, right_align, C_DIM)
	fmt.println(rule)
	for r in rows {
		write_row(r, widths, right_align, "")
	}
	if len(footer) > 0 {
		fmt.println(rule)
		write_row(footer, widths, right_align, C_BOLD)
	}
}

cmd_usage :: proc(cfg: Config, args: []string) {
	json_mode := false
	target_id := ""
	for a in args {
		if a == "--json" {
			json_mode = true
		} else if !strings.has_prefix(a, "-") {
			target_id = a
		}
	}

	if len(target_id) > 0 {
		sess, ok := load_session(cfg, target_id, context.temp_allocator)
		if !ok {
			fmt.eprintf("Error: could not load session '%s'\n", target_id)
			os.exit(1)
		}
		cost := session_cost_usd(sess)
		if json_mode {
			fmt.printf(
				"{{\"session_id\":%q,\"model\":%q,\"api_calls\":%d,\"tool_calls\":%d,\"prompt_tokens\":%d,\"cache_hit_tokens\":%d,\"cache_miss_tokens\":%d,\"completion_tokens\":%d,\"total_tokens\":%d,\"cost_usd\":%.6f}}\n",
				sess.id, sess.model, sess.usage.api_calls, sess.usage.tool_calls,
				sess.usage.total_prompt_tokens, sess.usage.total_cache_hit_tokens, sess.usage.total_cache_miss_tokens,
				sess.usage.total_completion_tokens, sess.usage.total_tokens, cost,
			)
			return
		}
		fmt.println(format_usage(&sess, cfg))
		return
	}

	rows := collect_session_usage_rows(cfg, context.temp_allocator)
	totals := fold_usage_totals(rows)
	if json_mode {
		fmt.printf(
			"{{\"sessions\":%d,\"api_calls\":%d,\"tool_calls\":%d,\"prompt_tokens\":%d,\"cache_hit_tokens\":%d,\"cache_miss_tokens\":%d,\"completion_tokens\":%d,\"total_tokens\":%d,\"cost_usd\":%.6f}}\n",
			totals.sessions, totals.api_calls, totals.tool_calls,
			totals.prompt_tokens, totals.cache_hit_tokens, totals.cache_miss_tokens,
			totals.completion_tokens, totals.total_tokens, totals.cost_usd,
		)
		return
	}

	// 1. Compact summary banner
	title := fmt.tprintf("melz Usage Report · %d sessions · %s API / %s tools · %s",
		totals.sessions, fmt_commas(totals.api_calls), fmt_commas(totals.tool_calls), format_usd(totals.cost_usd))
	box_w := visible_len(title) + 4
	bar_b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< box_w do strings.write_string(&bar_b, "─")
	bar := strings.to_string(bar_b)

	fmt.printf("\n  %s╭%s╮%s\n", C_DIM, bar, C_RESET)
	fmt.printf("  %s│%s  %smelz Usage Report%s · %d sessions · %s API / %s tools · %s%s%s  %s│%s\n",
		C_DIM, C_RESET, C_BOLD, C_RESET, totals.sessions,
		fmt_commas(totals.api_calls), fmt_commas(totals.tool_calls),
		C_GREEN, format_usd(totals.cost_usd), C_RESET, C_DIM, C_RESET)
	fmt.printf("  %s╰%s╯%s\n\n", C_DIM, bar, C_RESET)

	if len(rows) == 0 {
		fmt.println("  No saved sessions yet.")
		return
	}

	// 2. Daily breakdown table
	daily_map := make(map[string]int, 8, context.temp_allocator)
	daily := make([dynamic]Daily_Bucket, 0, 8, context.temp_allocator)
	for r in rows {
		if idx, exists := daily_map[r.date]; exists {
			d := &daily[idx]
			d.sessions += 1
			d.prompt_tokens += r.prompt_tokens
			d.cache_hit_tokens += r.cache_hit_tokens
			d.completion_tokens += r.completion_tokens
			d.total_tokens += r.total_tokens
			d.cost_usd += r.cost_usd
		} else {
			daily_map[r.date] = len(daily)
			append(&daily, Daily_Bucket{
				date              = r.date,
				sessions          = 1,
				prompt_tokens     = r.prompt_tokens,
				cache_hit_tokens  = r.cache_hit_tokens,
				completion_tokens = r.completion_tokens,
				total_tokens      = r.total_tokens,
				cost_usd          = r.cost_usd,
			})
		}
	}
	slice.sort_by(daily[:], proc(a, b: Daily_Bucket) -> bool { return a.date > b.date })

	fmt.printf("  %sDaily Breakdown%s\n", C_BOLD, C_RESET)
	daily_headers := []string{"Date", "Sessions", "Input", "Cache Hit", "Output", "Total Tokens", "Cost (USD)"}
	daily_align := []bool{false, true, true, true, true, true, true}
	daily_rows := make([][]string, len(daily), context.temp_allocator)
	for d, i in daily {
		row_cells := make([]string, 7, context.temp_allocator)
		row_cells[0] = d.date
		row_cells[1] = fmt_commas(d.sessions)
		row_cells[2] = fmt_commas(d.prompt_tokens)
		row_cells[3] = fmt_commas(d.cache_hit_tokens)
		row_cells[4] = fmt_commas(d.completion_tokens)
		row_cells[5] = fmt_commas(d.total_tokens)
		row_cells[6] = fmt.tprintf("%s%s%s", C_GREEN, format_usd(d.cost_usd), C_RESET)
		daily_rows[i] = row_cells
	}
	daily_footer := []string{
		"Total",
		fmt_commas(totals.sessions),
		fmt_commas(totals.prompt_tokens),
		fmt_commas(totals.cache_hit_tokens),
		fmt_commas(totals.completion_tokens),
		fmt_commas(totals.total_tokens),
		fmt.tprintf("%s%s%s", C_GREEN, format_usd(totals.cost_usd), C_RESET),
	}
	print_aligned_table(daily_headers, daily_rows, daily_footer, daily_align)

	// 3. Recent sessions table
	limit := min(len(rows), 8)
	fmt.printf("\n  %sRecent Sessions%s\n", C_BOLD, C_RESET)
	sess_headers := []string{"Session", "Date", "Model", "Tokens", "Cost", "Title"}
	sess_align := []bool{false, false, false, true, true, false}
	sess_rows := make([][]string, limit, context.temp_allocator)
	for i := 0; i < limit; i += 1 {
		r := rows[i]
		cells := make([]string, 6, context.temp_allocator)
		cells[0] = fmt.tprintf("%s%s%s", C_CYAN, r.id, C_RESET)
		cells[1] = fmt.tprintf("%s%s%s", C_DIM, r.date, C_RESET)
		cells[2] = r.model
		cells[3] = fmt_commas(r.total_tokens)
		cells[4] = r.cost_usd > 0 ? fmt.tprintf("%s%s%s", C_GREEN, format_usd(r.cost_usd), C_RESET) : fmt.tprintf("%s$0.00%s", C_DIM, C_RESET)
		cells[5] = clamp_plain(r.title, 36)
		sess_rows[i] = cells
	}
	print_aligned_table(sess_headers, sess_rows, nil, sess_align)

	if totals.estimated_count > 0 {
		fmt.printf("\n  %s* %d legacy session(s) estimated at off-peak cache-miss rates%s\n", C_DIM, totals.estimated_count, C_RESET)
	}
	fmt.println("")
}
