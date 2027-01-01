package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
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

aggregate_all_sessions_usage :: proc(cfg: Config) -> All_Usage_Totals {
	totals := All_Usage_Totals{}
	dir := cfg.sessions_dir
	if len(dir) == 0 do dir = ".melz/sessions"
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return totals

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

		totals.sessions += 1
		model := cfg.model
		if m, ok_m := json_str(root, "model"); ok_m && len(m) > 0 do model = m

		if u_obj, ok_u := root["usage"].(json.Object); ok_u {
			pt := json_int(u_obj, "total_prompt_tokens")
			ct := json_int(u_obj, "total_completion_tokens")
			tt := json_int(u_obj, "total_tokens")
			hit := json_int(u_obj, "total_cache_hit_tokens")
			miss := json_int(u_obj, "total_cache_miss_tokens")
			cost := json_f64(u_obj, "total_cost_usd")

			totals.api_calls += json_int(u_obj, "api_calls")
			totals.tool_calls += json_int(u_obj, "tool_calls")
			totals.prompt_tokens += pt
			totals.cache_hit_tokens += hit
			totals.cache_miss_tokens += miss
			totals.completion_tokens += ct
			totals.total_tokens += tt
			if cost > 0 {
				totals.cost_usd += cost
			} else if pt > 0 || ct > 0 {
				totals.cost_usd += estimate_legacy_cost_usd(model, pt, ct, hit, miss)
				totals.estimated_count += 1
			}
		}
	}
	return totals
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

	totals := aggregate_all_sessions_usage(cfg)
	if json_mode {
		fmt.printf(
			"{{\"sessions\":%d,\"api_calls\":%d,\"tool_calls\":%d,\"prompt_tokens\":%d,\"cache_hit_tokens\":%d,\"cache_miss_tokens\":%d,\"completion_tokens\":%d,\"total_tokens\":%d,\"cost_usd\":%.6f}}\n",
			totals.sessions, totals.api_calls, totals.tool_calls,
			totals.prompt_tokens, totals.cache_hit_tokens, totals.cache_miss_tokens,
			totals.completion_tokens, totals.total_tokens, totals.cost_usd,
		)
		return
	}

	fmt.printf("%smelz API Usage (all %d saved sessions)%s\n", C_BOLD, totals.sessions, C_RESET)
	fmt.printf("  Estimated spend:    %s%s%s", C_GREEN, format_usd(totals.cost_usd), C_RESET)
	if totals.estimated_count > 0 {
		fmt.printf(" %s(%d legacy session(s) estimated at off-peak rates)%s", C_DIM, totals.estimated_count, C_RESET)
	}
	fmt.println("")
	fmt.printf("  Total tokens:       %d  (prompt %d · completion %d)\n",
		totals.total_tokens, totals.prompt_tokens, totals.completion_tokens)
	if totals.cache_hit_tokens > 0 || totals.cache_miss_tokens > 0 {
		fmt.printf("  Prompt cache:       %d hit · %d miss\n", totals.cache_hit_tokens, totals.cache_miss_tokens)
	}
	fmt.printf("  API / tool calls:   %d API · %d tools\n", totals.api_calls, totals.tool_calls)

	sums := list_session_summaries(cfg, context.temp_allocator)
	if len(sums) > 0 {
		fmt.printf("\n%sRecent sessions:%s\n", C_DIM, C_RESET)
		limit := min(len(sums), 8)
		for i := 0; i < limit; i += 1 {
			s := sums[i]
			if len(s.title) > 0 {
				fmt.printf("  %-20s  %8s  %8d tok  %s\n", s.id, format_usd(s.cost_usd), s.total_tokens, s.title)
			} else {
				fmt.printf("  %-20s  %8s  %8d tok\n", s.id, format_usd(s.cost_usd), s.total_tokens)
			}
		}
	}
}
