local M = {}

local NO_THUMBNAIL = "no_thumbnail"
local TAIL_SCAN_BYTES = 64 * 1024
local BG_MAX_META_SIZE = 256 * 1024

-- Base64 lookup table mapping ASCII byte -> 0..63.
local B64_MAP = {}
do
	local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for i = 1, #chars do
		B64_MAP[chars:byte(i)] = i - 1
	end
end
local B64_PAD = string.byte("=")

local function decode_base64(data)
	local clean = data:gsub("%s+", "")
	local len = #clean
	if len == 0 then
		return nil, "empty base64 data"
	end
	if len % 4 ~= 0 then
		return nil, "invalid base64 length"
	end

	local out = {}
	local n = 0
	for i = 1, len, 4 do
		local b1, b2, b3, b4 = clean:byte(i, i + 3)
		local a, b = B64_MAP[b1], B64_MAP[b2]
		if not a or not b then
			return nil, "invalid base64 character"
		end

		if b3 == B64_PAD then
			if b4 ~= B64_PAD or i + 3 ~= len then
				return nil, "invalid base64 padding"
			end
			n = n + 1
			out[n] = string.char((a << 2) | (b >> 4))
		elseif b4 == B64_PAD then
			local c = B64_MAP[b3]
			if not c or i + 3 ~= len then
				return nil, "invalid base64 padding"
			end
			n = n + 1
			out[n] = string.char((a << 2) | (b >> 4), ((b & 0x0F) << 4) | (c >> 2))
		else
			local c, d = B64_MAP[b3], B64_MAP[b4]
			if not c or not d then
				return nil, "invalid base64 character"
			end
			n = n + 1
			out[n] = string.char(
				(a << 2) | (b >> 4),
				((b & 0x0F) << 4) | (c >> 2),
				((c & 0x03) << 6) | d
			)
		end
	end

	return table.concat(out)
end

local function trim(s)
	return (s:match("^%s*(.-)%s*$"))
end

local function unquote(s)
	s = trim(s)
	local inner = s:match('^"(.*)"$')
	return inner and trim(inner) or s
end

local function fmt_num(n, decimals)
	local s = string.format("%." .. decimals .. "f", n)
	if decimals > 0 then
		s = s:gsub("(%..-)0+$", "%1"):gsub("%.$", "")
	end
	return s
end

-- Slicers write multi-extruder values as comma- or semicolon-separated lists (e.g. "PLA;PLA").
local function dedupe_list(val, sep)
	if not val then
		return nil
	end
	local seen, items = {}, {}
	for part in val:gmatch("[^,;]+") do
		local clean = unquote(part)
		if clean ~= "" and not seen[clean] then
			seen[clean] = true
			items[#items + 1] = clean
		end
	end
	if #items == 0 then
		return nil
	end
	return table.concat(items, sep or ", ")
end

local function sum_numbers(val)
	if not val then
		return nil
	end
	local total, found = 0, false
	for part in val:gmatch("[^,;]+") do
		local num = tonumber(unquote(part))
		if num then
			total = total + num
			found = true
		end
	end
	return found and total or nil
end

local function nonzero_temp(val)
	if not val then
		return nil
	end
	local seen, items = {}, {}
	for part in val:gmatch("[^,;]+") do
		local clean = unquote(part):gsub("°?[Cc]$", "")
		local num = tonumber(clean)
		if num and num > 0 then
			local formatted = fmt_num(num, 0)
			if not seen[formatted] then
				seen[formatted] = true
				items[#items + 1] = formatted
			end
		end
	end
	if #items == 0 then
		return nil
	end
	return table.concat(items, "/")
end

local function format_duration(val)
	if not val then
		return nil
	end
	local secs = tonumber(val)
	if not secs then
		return trim(val)
	end
	secs = math.floor(secs + 0.5)
	if secs <= 0 then
		return nil
	end
	local d = secs // 86400
	secs = secs % 86400
	local h = secs // 3600
	secs = secs % 3600
	local m = secs // 60
	local s = secs % 60

	local parts = {}
	if d > 0 then
		parts[#parts + 1] = d .. "d"
	end
	if h > 0 then
		parts[#parts + 1] = h .. "h"
	end
	if m > 0 then
		parts[#parts + 1] = m .. "m"
	end
	if s > 0 and d == 0 then
		parts[#parts + 1] = s .. "s"
	end
	return #parts > 0 and table.concat(parts, " ") or nil
end

local function format_mm(val)
	if not val then
		return nil
	end
	local list = dedupe_list(val)
	if not list then
		return nil
	end
	if list:match("mm$") then
		return list
	end
	if tonumber(list) then
		return fmt_num(tonumber(list), 3) .. "mm"
	end
	return list .. "mm"
end

-- Keys recognized from slicer header/footer comments and .bgcode INI metadata blocks.
local META_KEYS = {
	["producer"] = true,
	["estimated printing time (normal mode)"] = true,
	["estimated printing time (silent mode)"] = true,
	["estimated printing time"] = true,
	["time"] = true,
	["total filament used [g]"] = true,
	["total filament weight [g]"] = true,
	["filament used [g]"] = true,
	["total filament length [mm]"] = true,
	["filament used [mm]"] = true,
	["filament used"] = true,
	["filament_type"] = true,
	["filament_settings_id"] = true,
	["layer_height"] = true,
	["layer height"] = true,
	["nozzle_diameter"] = true,
	["nozzle_temperature"] = true,
	["temperature"] = true,
	["first_layer_temperature"] = true,
	["bed_temperature"] = true,
	["textured_plate_temp"] = true,
	["hot_plate_temp"] = true,
	["eng_plate_temp"] = true,
	["cool_plate_temp"] = true,
	["first_layer_bed_temperature"] = true,
	["fill_density"] = true,
	["sparse_infill_density"] = true,
	["total layer number"] = true,
	["layer_count"] = true,
	["max_z_height"] = true,
	["maxz"] = true,
	["printer_model"] = true,
	["printer_settings_id"] = true,
	["target_machine.name"] = true,
	["gcode_flavor"] = true,
	["flavor"] = true,
}

local function parse_kv_line(raw, body, allow_colon)
	local slicer = body:match("^[Gg]enerated%s+by%s+(.+)$")
		or body:match("^[Gg]enerated%s+with%s+(.+)$")
	if slicer then
		raw._slicer = raw._slicer or trim(slicer)
		return
	end

	local k, v = body:match("^([^=:]+)=(.*)$")
	if not k and allow_colon then
		k, v = body:match("^([^:=]+):(.*)$")
	end
	if not k then
		return
	end

	k = trim(k):lower()
	if not META_KEYS[k] then
		return
	end
	v = trim(v)
	if v ~= "" then
		raw[k] = v
	end
end

local function normalize_meta(raw, is_bgcode, thumb)
	local meta = { is_bgcode = is_bgcode }

	if thumb then
		if thumb.w > 0 and thumb.h > 0 then
			meta.thumbnail = string.format("%dx%d (%s)", thumb.w, thumb.h, thumb.format)
		else
			meta.thumbnail = thumb.format
		end
	end

	meta.time = format_duration(
		raw["estimated printing time (normal mode)"]
			or raw["estimated printing time"]
			or raw["time"]
	)
	local silent = format_duration(raw["estimated printing time (silent mode)"])
	if silent and not meta.time then
		meta.time = silent
	elseif silent and silent ~= meta.time then
		meta.time_silent = silent
	end

	local weight_g = sum_numbers(
		raw["total filament used [g]"]
			or raw["total filament weight [g]"]
			or raw["filament used [g]"]
	)
	local weight_str
	if weight_g and weight_g > 0 then
		weight_str = fmt_num(weight_g, weight_g >= 10 and 1 or 2) .. "g"
	end

	local len_str
	local len_mm = sum_numbers(raw["total filament length [mm]"] or raw["filament used [mm]"])
	if len_mm and len_mm > 0 then
		len_str = len_mm >= 1000 and (fmt_num(len_mm / 1000, 2) .. "m") or (fmt_num(len_mm, 0) .. "mm")
	elseif raw["filament used"] then
		local num, unit = raw["filament used"]:match("^([%d%.]+)%s*(%a*)$")
		if num and tonumber(num) and tonumber(num) > 0 then
			local u = unit ~= "" and unit or "m"
			len_str = fmt_num(tonumber(num), 2) .. u
		end
	end

	if weight_str and len_str then
		meta.filament = weight_str .. " (" .. len_str .. ")"
	else
		meta.filament = weight_str or len_str
	end

	meta.material = dedupe_list(raw["filament_type"]) or dedupe_list(raw["filament_settings_id"])
	meta.layer_height = format_mm(raw["layer_height"] or raw["layer height"])
	meta.nozzle = format_mm(raw["nozzle_diameter"])

	local nozzle_temp = nonzero_temp(raw["nozzle_temperature"])
		or nonzero_temp(raw["temperature"])
		or nonzero_temp(raw["first_layer_temperature"])
	local bed_temp = nonzero_temp(raw["bed_temperature"])
		or nonzero_temp(raw["textured_plate_temp"])
		or nonzero_temp(raw["hot_plate_temp"])
		or nonzero_temp(raw["eng_plate_temp"])
		or nonzero_temp(raw["cool_plate_temp"])
		or nonzero_temp(raw["first_layer_bed_temperature"])
	if nozzle_temp and bed_temp then
		meta.temps = nozzle_temp .. "°C / " .. bed_temp .. "°C"
	elseif nozzle_temp then
		meta.temps = nozzle_temp .. "°C"
	elseif bed_temp then
		meta.temps = "bed " .. bed_temp .. "°C"
	end

	meta.infill = raw["fill_density"] or raw["sparse_infill_density"]
	meta.layers = raw["total layer number"] or raw["layer_count"]
	meta.height = format_mm(raw["max_z_height"] or raw["maxz"])
	meta.printer = unquote(
		raw["printer_model"]
			or raw["printer_settings_id"]
			or raw["target_machine.name"]
			or ""
	)
	if meta.printer == "" then
		meta.printer = nil
	end

	local slicer = raw["producer"] or raw["_slicer"]
	if slicer then
		slicer = trim(slicer:gsub("%s+on%s+%d%d%d%d%-%d%d%-%d%d.*$", ""))
		if slicer ~= "" then
			meta.slicer = slicer
		end
	end

	meta.flavor = raw["gcode_flavor"] or raw["flavor"]

	meta.has_info = (
		meta.time
		or meta.filament
		or meta.material
		or meta.layer_height
		or meta.nozzle
		or meta.temps
		or meta.infill
		or meta.layers
		or meta.height
		or meta.printer
		or meta.slicer
	) ~= nil

	return meta
end

-- Slicers embed the same picture at several sizes (e.g. a 16x16 icon for the printer's file list
-- and a 300x300 preview). Prefer the most pixels; break ties on payload size.
local function bigger(w, h, len, best)
	if not best then
		return true
	end
	local area, best_area = w * h, best.w * best.h
	if area ~= best_area then
		return area > best_area
	end
	return len > best.len
end

-- Whitelisted text G-code thumbnail tags; excludes non-image formats such as COLPIC (raw RGB565).
local ASCII_THUMB_FORMAT = {
	[""] = "PNG",
	_PNG = "PNG",
	_JPG = "JPG",
	_JPEG = "JPG",
	_QOI = "QOI",
}

-- Text G-code: base64 inside `; thumbnail[_PNG|_JPG|_JPEG|_QOI] begin WxH LEN` ... `end`
-- comment blocks in the header.
local function extract_ascii_thumbnail(f)
	local block, best = nil, nil

	for raw_line in f:lines() do
		local line = raw_line:gsub("\r$", "")
		if not block then
			local tag, rest = line:match("^%s*;%s*thumbnail(%S*)%s+begin(.*)$")
			if tag and ASCII_THUMB_FORMAT[tag:upper()] then
				local w, h = rest:match("(%d+)x(%d+)")
				block = { tag = tag:upper(), w = tonumber(w) or 0, h = tonumber(h) or 0, parts = {} }
			elseif line:match("%S") and not line:match("^%s*;") then
				-- Thumbnails live in header comments; stop once G-code commands begin.
				break
			end
		else
			local end_tag = line:match("^%s*;%s*thumbnail(%S*)%s+end")
			if end_tag and (end_tag:upper() == block.tag or end_tag == "") then
				local b64 = table.concat(block.parts)
				if #b64 > 0 and bigger(block.w, block.h, #b64, best) then
					best = { w = block.w, h = block.h, len = #b64, data = b64 }
				end
				block = nil
			elseif line:match("%S") and not line:match("^%s*;") then
				-- Unclosed thumbnail block before G-code commands; abandon it instead of buffering the file.
				block = nil
				break
			elseif line:match("^%s*;") then
				block.parts[#block.parts + 1] = line:gsub("^%s*;%s?", "")
			end
		end
	end

	if not best then
		return nil, NO_THUMBNAIL
	end
	local decoded, err = decode_base64(best.data)
	if not decoded then
		return nil, "Base64 decode failed: " .. err
	end
	return decoded
end

-- Reads header comments (stopping at G-code commands, skipping thumbnail payloads) plus a tail
-- window for slicer footers (`estimated printing time`, `filament used`, config blocks).
local function extract_ascii_metadata(f)
	local raw, best_thumb = {}, nil
	local in_thumb = false

	for raw_line in f:lines() do
		local line = raw_line:gsub("\r$", "")
		if in_thumb then
			if line:match("^%s*;%s*thumbnail%S*%s+end") then
				in_thumb = false
			elseif line:match("%S") and not line:match("^%s*;") then
				break
			end
		else
			local tag, rest = line:match("^%s*;%s*thumbnail(%S*)%s+begin(.*)$")
			if tag then
				in_thumb = true
				local fmt = ASCII_THUMB_FORMAT[tag:upper()]
				if fmt then
					local w, h, len = rest:match("(%d+)x(%d+)%s*(%d*)")
					local tw, th, tlen = tonumber(w) or 0, tonumber(h) or 0, tonumber(len) or 0
					if bigger(tw, th, tlen, best_thumb) then
						best_thumb = { w = tw, h = th, len = tlen, format = fmt }
					end
				end
			elseif line:match("^%s*;") then
				parse_kv_line(raw, trim(line:gsub("^%s*;+", "")), true)
			elseif line:match("%S") then
				break
			end
		end
	end

	local header_end = f:seek()
	local file_size = f:seek("end")
	if file_size and header_end and file_size > header_end then
		local tail_start = math.max(header_end, file_size - TAIL_SCAN_BYTES)
		if f:seek("set", tail_start) then
			if tail_start > header_end then
				f:read("l") -- align to the next full line after mid-file seek
			end
			for raw_line in f:lines() do
				local line = raw_line:gsub("\r$", "")
				if line:match("^%s*;") then
					parse_kv_line(raw, trim(line:gsub("^%s*;+", "")), true)
				end
			end
		end
	end

	return normalize_meta(raw, false, best_thumb)
end

-- Binary G-code (libbgcode spec): after the 4-byte "GCDE" magic come a u32 version and a u16
-- checksum type, then blocks of `u16 type, u16 compression, u32 size[, u32 compressed size]`,
-- type-specific parameters, data, and an optional checksum. Little-endian throughout.
local BG_FILE_META, BG_GCODE, BG_SLICER_META, BG_PRINTER_META, BG_PRINT_META, BG_THUMBNAIL =
	0, 1, 2, 3, 4, 5
local BG_PARAM_SIZE = {
	[BG_FILE_META] = 2,
	[BG_GCODE] = 2,
	[BG_SLICER_META] = 2,
	[BG_PRINTER_META] = 2,
	[BG_PRINT_META] = 2,
	[BG_THUMBNAIL] = 6,
}
local BG_META_BLOCKS = {
	[BG_FILE_META] = true,
	[BG_SLICER_META] = true,
	[BG_PRINTER_META] = true,
	[BG_PRINT_META] = true,
}
local BG_CHECKSUM_SIZE = { [0] = 0, [1] = 4 } -- none, CRC32
local BG_FORMAT_NAME = { [0] = "PNG", [1] = "JPG", [2] = "QOI" }

local function read_exact(f, n)
	local s = f:read(n)
	if not s or #s < n then
		return nil
	end
	return s
end

-- Walks .bgcode blocks up to the first G-code block.
-- When `want_thumb` is true, extracts raw bytes of the largest uncompressed thumbnail.
-- When `want_meta` is true, parses uncompressed INI metadata blocks and records thumbnail info.
local function scan_bgcode(f, want_thumb, want_meta)
	local header = read_exact(f, 6)
	if not header then
		return nil, "truncated .bgcode header"
	end
	local version, checksum_type = string.unpack("<I4I2", header)
	if version ~= 1 then
		return nil, string.format("unsupported .bgcode version %d", version)
	end
	local checksum_size = BG_CHECKSUM_SIZE[checksum_type]
	if not checksum_size then
		return nil, string.format("unsupported .bgcode checksum type %d", checksum_type)
	end

	local best_thumb, raw = nil, want_meta and {} or nil
	while true do
		local bh = f:read(8)
		if not bh or #bh == 0 then
			break -- EOF
		end
		if #bh < 8 then
			return nil, "truncated .bgcode block header"
		end

		local kind, compression, size = string.unpack("<I2I2I4", bh)
		local param_size = BG_PARAM_SIZE[kind]
		if not param_size then
			return nil, string.format("unsupported .bgcode block type %d", kind)
		end

		if compression ~= 0 then
			local cs = read_exact(f, 4)
			if not cs then
				return nil, "truncated .bgcode block header"
			end
			size = string.unpack("<I4", cs)
		end
		if kind == BG_GCODE then
			break -- thumbnails and metadata blocks precede G-code blocks
		end

		local params = read_exact(f, param_size)
		if not params then
			return nil, "truncated .bgcode block parameters"
		end

		local skip = size
		if kind == BG_THUMBNAIL and compression == 0 and size > 0 then
			local format, w, h = string.unpack("<I2I2I2", params)
			local fmt_name = BG_FORMAT_NAME[format]
			if fmt_name and bigger(w, h, size, best_thumb) then
				if want_thumb then
					local data = read_exact(f, size)
					if not data then
						return nil, "truncated .bgcode thumbnail"
					end
					best_thumb = { w = w, h = h, len = size, format = fmt_name, data = data }
					skip = 0
				else
					best_thumb = { w = w, h = h, len = size, format = fmt_name }
				end
			end
		elseif want_meta and BG_META_BLOCKS[kind] and compression == 0 and size > 0 and size <= BG_MAX_META_SIZE then
			local encoding = string.unpack("<I2", params)
			if encoding == 0 then -- INI encoding
				local data = read_exact(f, size)
				if not data then
					return nil, "truncated .bgcode metadata block"
				end
				for line in data:gmatch("[^\r\n]+") do
					parse_kv_line(raw, line, false)
				end
				skip = 0
			end
		end

		if not f:seek("cur", skip + checksum_size) then
			return nil, "truncated .bgcode block"
		end
	end

	return { thumb = best_thumb, raw = raw }
end

-- Returns raw bytes (PNG, JPG or QOI) of the largest embedded thumbnail, or (nil, NO_THUMBNAIL),
-- or (nil, error_message).
local function extract_thumbnail(path)
	local f, err = io.open(path, "rb")
	if not f then
		return nil, tostring(err)
	end

	local data
	if f:read(4) == "GCDE" then
		local res, scan_err = scan_bgcode(f, true, false)
		if not res then
			err = scan_err
		elseif res.thumb then
			data = res.thumb.data
		else
			err = NO_THUMBNAIL
		end
	else
		f:seek("set", 0)
		data, err = extract_ascii_thumbnail(f)
	end

	f:close()
	return data, err
end

local function extract_metadata(path)
	local f, err = io.open(path, "rb")
	if not f then
		return nil, tostring(err)
	end

	local meta
	if f:read(4) == "GCDE" then
		local res, scan_err = scan_bgcode(f, false, true)
		if res then
			meta = normalize_meta(res.raw, true, res.thumb)
		else
			err = scan_err
		end
	else
		f:seek("set", 0)
		meta = extract_ascii_metadata(f)
	end

	f:close()
	return meta, err
end

local function read_head_lines(path, max_lines)
	if max_lines <= 0 then
		return {}
	end
	local f = io.open(path, "rb")
	if not f then
		return {}
	end
	local lines = {}
	for raw_line in f:lines() do
		lines[#lines + 1] = ui.Line(raw_line:gsub("\r$", ""))
		if #lines >= max_lines then
			break
		end
	end
	f:close()
	return lines
end

-- Builds compact styled lines (2-4 lines) to render beneath the thumbnail in `M:peek`.
local function build_summary_lines(meta)
	if not meta or not meta.has_info then
		return {}, {}
	end

	local groups = {
		{
			{ "Time", meta.time },
			{ "Filament", meta.filament },
		},
		{
			{ "Material", meta.material },
			{ "Layer", meta.layer_height },
			{ "Nozzle", meta.nozzle },
		},
		{
			{ "Temps", meta.temps },
			{ "Infill", meta.infill },
			{ "Layers", meta.layers },
		},
		{
			meta.printer and { "Printer", meta.printer } or { "Slicer", meta.slicer },
		},
	}

	local lines, plains = {}, {}
	for _, group in ipairs(groups) do
		local spans, parts = {}, {}
		for _, item in ipairs(group) do
			local label, val = item[1], item[2]
			if val then
				if #spans > 0 then
					spans[#spans + 1] = ui.Span("  ")
					parts[#parts + 1] = "  "
				end
				spans[#spans + 1] = ui.Span(label .. ": "):dim()
				spans[#spans + 1] = ui.Span(val)
				parts[#parts + 1] = label .. ": " .. val
			end
		end
		if #spans > 0 then
			lines[#lines + 1] = ui.Line(spans)
			plains[#plains + 1] = table.concat(parts)
		end
	end
	return lines, plains
end

local function metadata_entries(meta)
	local entries = {
		{ "Print time", meta.time },
		{ "Silent time", meta.time_silent },
		{ "Filament", meta.filament },
		{ "Material", meta.material },
		{ "Layer height", meta.layer_height },
		{ "Nozzle", meta.nozzle },
		{ "Temps", meta.temps },
		{ "Infill", meta.infill },
		{ "Layers", meta.layers },
		{ "Max Z", meta.height },
		{ "Printer", meta.printer },
		{ "Slicer", meta.slicer },
		{ "Flavor", meta.flavor },
	}
	local out = {}
	for _, entry in ipairs(entries) do
		if entry[2] then
			out[#out + 1] = entry
		end
	end
	return out
end

local function preview_fallback(job, path, meta)
	if meta and meta.has_info then
		local lines = {
			ui.Line(ui.Span(meta.is_bgcode and "Binary G-code" or "G-code"):fg("green"):bold()),
		}
		for _, entry in ipairs(metadata_entries(meta)) do
			lines[#lines + 1] = ui.Line {
				ui.Span(string.format("%-14s", entry[1] .. ":")):dim(),
				ui.Span(entry[2]),
			}
		end

		if not meta.is_bgcode then
			local remaining = job.area.h - #lines - 1
			if remaining > 0 then
				lines[#lines + 1] = ui.Line("")
				for _, l in ipairs(read_head_lines(path, remaining)) do
					lines[#lines + 1] = l
				end
			end
		end
		return ya.preview_widget(job, ui.Text(lines):area(job.area):wrap(ui.Wrap.YES))
	end

	if meta and meta.is_bgcode then
		return ya.preview_widget(
			job,
			ui.Text("Binary G-code (no embedded thumbnail or readable metadata)")
				:area(job.area)
				:wrap(ui.Wrap.YES)
		)
	end

	return require("code"):peek(job)
end

function M:peek(job)
	if not job.file.path then
		return ya.preview_widget(job, Err("G-code preview requires a local file"))
	end

	local start, cache = os.clock(), ya.file_cache(job)
	local ok, err = self:preload(job)
	if not ok or err then
		return ya.preview_widget(job, err)
	end

	local path = tostring(job.file.path)
	local meta, meta_err = extract_metadata(path)

	-- Yazi v26.9 has `fs.cha(url, follow)`; newer builds replaced it with `fs.lstat(url)`.
	local cha = cache and (fs.lstat or fs.cha)(cache)
	if not cha or cha.len == 0 then
		if meta_err then
			return ya.preview_widget(job, Err("%s", meta_err))
		end
		return preview_fallback(job, path, meta)
	end

	local summary, plains = build_summary_lines(meta)
	local reserved = 0
	if #summary > 0 then
		local width = math.max(1, job.area.w)
		for _, s in ipairs(plains) do
			local len = utf8.len(s) or #s
			reserved = reserved + math.max(1, math.ceil(len / width))
		end
		reserved = reserved + 1 -- blank separator row between image and metadata
	end

	local img_area = job.area
	local show_summary = reserved > 0 and job.area.h >= reserved + 6
	if show_summary then
		img_area = ui.Rect {
			x = job.area.x,
			y = job.area.y,
			w = job.area.w,
			h = job.area.h - reserved,
		}
	end

	local delay = rt and rt.preview and rt.preview.image_delay or 0
	if delay > 0 then
		ya.sleep(math.max(0, delay / 1000 + start - os.clock()))
	end

	local rendered, show_err = ya.image_show(cache, img_area)
	if show_err then
		return ya.preview_widget(job, show_err)
	end

	if show_summary then
		local text_y = (rendered and rendered.y and rendered.h)
			and (rendered.y + rendered.h + 1)
			or (img_area.y + img_area.h + 1)
		local bottom = job.area.y + job.area.h
		if text_y < bottom then
			local text_area = ui.Rect {
				x = job.area.x,
				y = text_y,
				w = job.area.w,
				h = bottom - text_y,
			}
			return ya.preview_widget(job, ui.Text(summary):area(text_area):wrap(ui.Wrap.YES))
		end
	end

	ya.preview_widget(job, nil)
end

-- Returns (complete, err) per Yazi's preloader contract: `false` means "retry later",
-- so permanent failures return `true` with an error, and files without a thumbnail
-- return `true` without an error so `M:peek` can fall back cleanly.
function M:preload(job)
	if not job.file.path then
		return true, Err("G-code preview requires a local file")
	end

	-- Yazi's own cache: honours `[preview] cache_dir`, keyed on the file's
	-- url/mtime/size, and wiped by `yazi --clear-cache`.
	local cache = ya.file_cache(job)
	if not cache then
		return true, Err("G-code file is inside Yazi's cache dir")
	end

	local cha = (fs.lstat or fs.cha)(cache)
	if cha and cha.len > 0 then
		return true
	end

	local data, ext_err = extract_thumbnail(tostring(job.file.path))
	if not data then
		if ext_err == NO_THUMBNAIL then
			return true
		end
		return true, Err("%s", ext_err)
	end

	-- Hand the raw PNG/JPG/QOI to Yazi's own image pipeline instead of caching it as-is: it
	-- downscales to `[preview] max_width/max_height` and re-encodes to PNG/JPEG, which every
	-- image backend can show (ueberzugpp and chafa read the file themselves and may not know QOI).
	local raw = Url(string.format("%s.%08x.raw", tostring(cache), math.random(0, 0x7fffffff)))
	local written, write_err = fs.write(raw, data)
	if not written then
		return false, Err("Failed to write thumbnail: %s", write_err)
	end

	local ok, pre_err = ya.image_precache(raw, cache)
	-- Best effort: a leftover temp file is harmless and goes with `yazi --clear-cache`.
	fs.remove("file", raw)
	if not ok then
		return true, Err("Failed to decode thumbnail: %s", pre_err)
	end
	return true
end

function M:spot(job)
	if not job.file.path then
		return require("file"):spot(job)
	end

	local meta, err = extract_metadata(tostring(job.file.path))
	local rows = {
		ui.Row({ "G-code" }):style(ui.Style():fg("green")),
	}
	if err then
		rows[#rows + 1] = ui.Row { " Error:", err }
	elseif meta then
		rows[#rows + 1] = ui.Row { " Format:", meta.is_bgcode and "Binary (.bgcode)" or "ASCII" }
		rows[#rows + 1] = ui.Row { " Thumbnail:", meta.thumbnail or "none" }
		for _, entry in ipairs(metadata_entries(meta)) do
			rows[#rows + 1] = ui.Row { " " .. entry[1] .. ":", entry[2] }
		end
	end
	rows[#rows + 1] = ui.Row {}

	for _, row in ipairs(require("file"):spot_base(job)) do
		rows[#rows + 1] = row
	end

	ya.spot_table(
		job,
		ui.Table(rows)
			:area(ui.Pos { "center", w = 60, h = 20 })
			:row(1)
			:col(1)
			:col_style(th.spot.tbl_col)
			:cell_style(th.spot.tbl_cell)
			:widths { ui.Constraint.Length(15), ui.Constraint.Fill(1) }
	)
end

function M:seek() end

return M
