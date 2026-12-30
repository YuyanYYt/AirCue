use serde_json::{Value, json};
use std::collections::HashSet;

use crate::{Action, Point, clean, normalize_keys, parse_color, secret, validated};

const DEFAULT_COLOR: &str = "red";
const DEFAULT_SIZE: f64 = 3.0;
const DEFAULT_BG_COLOR: &str = "black";

pub fn parse_dsl(bytes: &[u8]) -> Value {
    let Ok(raw) = std::str::from_utf8(bytes) else {
        return err_json("输入不是有效的 UTF-8 文本。");
    };
    let trimmed = strip_markdown_fence(raw.trim());
    if trimmed.is_empty() {
        return err_json("指令内容为空。");
    }

    if trimmed.starts_with('{') {
        return parse_json_object(trimmed.as_bytes());
    }
    if trimmed.starts_with('[') {
        return parse_json_array(trimmed);
    }

    let line_res = parse_line_dsl(trimmed);
    if line_res.get("error").is_some() {
        if let Some(recovered) = try_extract_prose_plus_json_object(trimmed) {
            return recovered;
        }
    }
    line_res
}

fn err_json(msg: &str) -> Value {
    json!({ "error": msg, "invalid": true })
}

fn strip_markdown_fence(s: &str) -> &str {
    let mut cur = s.trim();
    if !cur.starts_with("```") {
        return cur;
    }
    if let Some(nl) = cur.find('\n') {
        cur = &cur[nl + 1..];
    } else {
        return "";
    }
    cur = cur.trim();
    if let Some(without_end) = cur.strip_suffix("```") {
        without_end.trim()
    } else {
        cur
    }
}

fn parse_json_object(bytes: &[u8]) -> Value {
    let cleaned = crate::sanitize_json_commas(bytes);
    let effective = cleaned.as_deref().unwrap_or(bytes);
    let comma_repaired = cleaned.is_some();
    if !validate_no_duplicate_json_keys(effective) {
        return err_json("JSON 存在重复键或格式无效。");
    }
    if let Some(drawing_res) = try_parse_drawing_json(effective) {
        return match drawing_res {
            Ok(drawing) => json!({ "commands": [drawing], "repaired": comma_repaired }),
            Err(msg) => err_json(&msg),
        };
    }
    let val = validated(effective);
    if let Some(action) = val.get("action") {
        let repaired = comma_repaired || val.get("repaired").and_then(|v| v.as_bool()).unwrap_or(false);
        return json!({
            "commands": [{ "type": "action", "action": action }],
            "repaired": repaired
        });
    }
    val
}

fn try_extract_prose_plus_json_object(s: &str) -> Option<Value> {
    let (narration, json_candidate) = if let Some(fence_idx) = s.find("```") {
        let prefix = s[..fence_idx].trim();
        let fenced = strip_markdown_fence(s[fence_idx..].trim());
        (prefix, fenced)
    } else if let Some(brace_idx) = s.find('{') {
        let prefix = s[..brace_idx].trim();
        let body = s[brace_idx..].trim();
        (prefix, body)
    } else {
        return None;
    };
    if !json_candidate.starts_with('{') || !json_candidate.ends_with('}') {
        return None;
    }
    if narration.contains('{') || narration.contains('}') || narration.contains('[') || narration.contains(']') {
        return None;
    }
    let parsed = parse_json_object(json_candidate.as_bytes());
    if parsed.get("error").is_some() {
        return None;
    }
    let cmds = parsed.get("commands")?.as_array()?;
    let mut combined = Vec::with_capacity(cmds.len() + 1);
    if !narration.is_empty() {
        let collapsed = narration.split_whitespace().collect::<Vec<_>>().join(" ");
        if collapsed.is_empty() || !clean(&collapsed, 240) || secret(&collapsed) {
            return None;
        }
        combined.push(json!({ "type": "speech", "text": collapsed }));
    }
    combined.extend(cmds.iter().cloned());
    Some(json!({ "commands": combined, "repaired": true }))
}

fn validate_no_duplicate_json_keys(bytes: &[u8]) -> bool {
    struct Scanner<'a> {
        b: &'a [u8],
        i: usize,
    }
    impl<'a> Scanner<'a> {
        fn skip_ws(&mut self) {
            while self.i < self.b.len() && matches!(self.b[self.i], b' ' | b'\t' | b'\r' | b'\n') {
                self.i += 1;
            }
        }
        fn parse_hex4(&mut self) -> Option<u32> {
            if self.i + 4 > self.b.len() {
                return None;
            }
            let mut v: u32 = 0;
            for k in 0..4 {
                let c = self.b[self.i + k];
                let d = match c {
                    b'0'..=b'9' => (c - b'0') as u32,
                    b'a'..=b'f' => (c - b'a' + 10) as u32,
                    b'A'..=b'F' => (c - b'A' + 10) as u32,
                    _ => return None,
                };
                v = (v << 4) | d;
            }
            self.i += 4;
            Some(v)
        }
        fn parse_string(&mut self) -> Option<String> {
            if self.b.get(self.i) != Some(&b'"') {
                return None;
            }
            self.i += 1;
            let mut out = String::new();
            while self.i < self.b.len() {
                let byte = self.b[self.i];
                if byte == b'"' {
                    self.i += 1;
                    return Some(out);
                }
                if byte < 0x20 {
                    return None;
                }
                if byte == b'\\' {
                    self.i += 1;
                    let esc = *self.b.get(self.i)?;
                    self.i += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000C}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let cp1 = self.parse_hex4()?;
                            if (0xD800..=0xDBFF).contains(&cp1) {
                                if self.b.get(self.i) != Some(&b'\\') || self.b.get(self.i + 1) != Some(&b'u') {
                                    return None;
                                }
                                self.i += 2;
                                let cp2 = self.parse_hex4()?;
                                if !(0xDC00..=0xDFFF).contains(&cp2) {
                                    return None;
                                }
                                let scalar = 0x10000 + ((cp1 - 0xD800) << 10) + (cp2 - 0xDC00);
                                out.push(char::from_u32(scalar)?);
                            } else if (0xDC00..=0xDFFF).contains(&cp1) {
                                return None;
                            } else {
                                out.push(char::from_u32(cp1)?);
                            }
                        }
                        _ => return None,
                    }
                    continue;
                }
                let s = std::str::from_utf8(&self.b[self.i..]).ok()?;
                let ch = s.chars().next()?;
                out.push(ch);
                self.i += ch.len_utf8();
            }
            None
        }
        fn parse_number(&mut self) -> bool {
            let start = self.i;
            if self.b.get(self.i) == Some(&b'-') {
                self.i += 1;
            }
            match self.b.get(self.i) {
                Some(b'0') => self.i += 1,
                Some(b'1'..=b'9') => {
                    self.i += 1;
                    while matches!(self.b.get(self.i), Some(b'0'..=b'9')) {
                        self.i += 1;
                    }
                }
                _ => return false,
            }
            if self.b.get(self.i) == Some(&b'.') {
                self.i += 1;
                if !matches!(self.b.get(self.i), Some(b'0'..=b'9')) {
                    return false;
                }
                while matches!(self.b.get(self.i), Some(b'0'..=b'9')) {
                    self.i += 1;
                }
            }
            if matches!(self.b.get(self.i), Some(b'e' | b'E')) {
                self.i += 1;
                if matches!(self.b.get(self.i), Some(b'+' | b'-')) {
                    self.i += 1;
                }
                if !matches!(self.b.get(self.i), Some(b'0'..=b'9')) {
                    return false;
                }
                while matches!(self.b.get(self.i), Some(b'0'..=b'9')) {
                    self.i += 1;
                }
            }
            self.i > start
        }
        fn parse_value(&mut self, depth: usize) -> bool {
            if depth > 64 {
                return false;
            }
            self.skip_ws();
            match self.b.get(self.i).copied() {
                Some(b'{') => {
                    self.i += 1;
                    self.skip_ws();
                    if self.b.get(self.i) == Some(&b'}') {
                        self.i += 1;
                        return true;
                    }
                    let mut keys = HashSet::new();
                    loop {
                        self.skip_ws();
                        let Some(key) = self.parse_string() else {
                            return false;
                        };
                        if !keys.insert(key) {
                            return false;
                        }
                        self.skip_ws();
                        if self.b.get(self.i) != Some(&b':') {
                            return false;
                        }
                        self.i += 1;
                        if !self.parse_value(depth + 1) {
                            return false;
                        }
                        self.skip_ws();
                        match self.b.get(self.i) {
                            Some(b',') => self.i += 1,
                            Some(b'}') => {
                                self.i += 1;
                                return true;
                            }
                            _ => return false,
                        }
                    }
                }
                Some(b'[') => {
                    self.i += 1;
                    self.skip_ws();
                    if self.b.get(self.i) == Some(&b']') {
                        self.i += 1;
                        return true;
                    }
                    loop {
                        if !self.parse_value(depth + 1) {
                            return false;
                        }
                        self.skip_ws();
                        match self.b.get(self.i) {
                            Some(b',') => self.i += 1,
                            Some(b']') => {
                                self.i += 1;
                                return true;
                            }
                            _ => return false,
                        }
                    }
                }
                Some(b'"') => self.parse_string().is_some(),
                Some(b't') if self.b[self.i..].starts_with(b"true") => {
                    self.i += 4;
                    true
                }
                Some(b'f') if self.b[self.i..].starts_with(b"false") => {
                    self.i += 5;
                    true
                }
                Some(b'n') if self.b[self.i..].starts_with(b"null") => {
                    self.i += 4;
                    true
                }
                Some(b'-' | b'0'..=b'9') => self.parse_number(),
                _ => false,
            }
        }
    }

    let mut scanner = Scanner { b: bytes, i: 0 };
    if !scanner.parse_value(0) {
        return false;
    }
    scanner.skip_ws();
    scanner.i == bytes.len()
}

fn parse_json_array(s: &str) -> Value {
    let Some(elements) = split_top_level_json_array(s) else {
        return err_json("JSON 数组格式无效。");
    };
    if elements.is_empty() {
        return err_json("JSON 动作数组不能为空。");
    }
    let mut commands = Vec::with_capacity(elements.len());
    let mut any_repaired = false;
    for elem in elements {
        let elem_trimmed = elem.trim();
        if !elem_trimmed.starts_with('{') {
            return err_json("JSON 数组元素必须是对象。");
        }
        let parsed = parse_json_object(elem_trimmed.as_bytes());
        if parsed.get("error").is_some() {
            return parsed;
        }
        if parsed.get("repaired").and_then(|v| v.as_bool()) == Some(true) {
            any_repaired = true;
        }
        if let Some(arr) = parsed.get("commands").and_then(|v| v.as_array()) {
            commands.extend(arr.iter().cloned());
        }
    }
    json!({ "commands": commands, "repaired": any_repaired })
}

fn split_top_level_json_array(s: &str) -> Option<Vec<&str>> {
    let bytes = s.as_bytes();
    if bytes.first() != Some(&b'[') || bytes.last() != Some(&b']') {
        return None;
    }
    let mut out = Vec::new();
    let mut depth: i32 = 0;
    let mut in_string = false;
    let mut escaped = false;
    let mut start: Option<usize> = None;

    for (i, &b) in bytes.iter().enumerate() {
        if i == 0 {
            continue;
        }
        if in_string {
            if escaped {
                escaped = false;
            } else if b == b'\\' {
                escaped = true;
            } else if b == b'"' {
                in_string = false;
            }
            continue;
        }
        if b == b'"' {
            in_string = true;
            if depth == 0 && start.is_none() {
                start = Some(i);
            }
            continue;
        }
        if depth == 0 {
            if i == bytes.len() - 1 {
                if let Some(st) = start {
                    let slice = s[st..i].trim();
                    if !slice.is_empty() {
                        out.push(slice);
                    }
                }
                return Some(out);
            }
            if b.is_ascii_whitespace() {
                continue;
            }
            if b == b',' {
                let st = start.take()?;
                let slice = s[st..i].trim();
                if slice.is_empty() {
                    return None;
                }
                out.push(slice);
                continue;
            }
            if start.is_none() {
                start = Some(i);
            }
        }
        match b {
            b'{' | b'[' => depth += 1,
            b'}' | b']' => {
                if depth == 0 {
                    return None;
                }
                depth -= 1;
            }
            _ => {}
        }
    }
    None
}

fn try_parse_drawing_json(bytes: &[u8]) -> Option<Result<Value, String>> {
    let v: Value = serde_json::from_slice(bytes).ok()?;
    let obj = v.as_object()?;

    if obj.get("type").and_then(|x| x.as_str()) == Some("drawing") || obj.contains_key("primitive") {
        let Some(prim) = obj.get("primitive").and_then(|x| x.as_str()) else {
            return Some(Err("绘图 JSON 缺少有效的 primitive 字段。".into()));
        };
        return Some(validate_drawing_json_obj(&prim.trim().to_ascii_lowercase(), obj));
    }

    let kind = obj
        .get("kind")
        .or_else(|| obj.get("action"))
        .and_then(|x| x.as_str())?
        .trim()
        .to_ascii_lowercase();

    if kind == "annotate" {
        if let Some(shape_val) = obj.get("shape") {
            if !shape_val.is_null() && !shape_val.is_string() {
                return Some(Err("annotate 的 shape 必须是字符串。".into()));
            }
        }
        let shape = obj
            .get("shape")
            .and_then(|x| x.as_str())
            .unwrap_or("box")
            .trim()
            .to_ascii_lowercase();
        let has_semantic_annotate_fields = obj.contains_key("mark_box")
            || obj.contains_key("mark_id")
            || obj.contains_key("stay")
            || obj.contains_key("summary");
        let has_freehand_only_fields = obj.contains_key("points")
            || obj.contains_key("radius")
            || obj.contains_key("r")
            || obj.contains_key("startAngle")
            || obj.contains_key("start_angle")
            || obj.contains_key("endAngle")
            || obj.contains_key("end_angle")
            || obj.contains_key("center")
            || obj.contains_key("point")
            || (!has_semantic_annotate_fields
                && (obj.contains_key("size")
                    || obj.contains_key("strokeWidth")
                    || obj.contains_key("stroke_width")
                    || obj.contains_key("speed")));
        let has_endpoints = obj.contains_key("from") || obj.contains_key("to");
        let has_box_coords = obj.contains_key("x")
            || obj.contains_key("y")
            || obj.contains_key("w")
            || obj.contains_key("h")
            || obj.contains_key("mark_box");
        let is_pure_drawing_shape =
            matches!(shape.as_str(), "line" | "polyline" | "arc" | "text1" | "label")
                || (matches!(shape.as_str(), "rectangle" | "rect")
                    && !has_semantic_annotate_fields
                    && !obj.contains_key("color"));
        let is_freehand_endpoints =
            has_endpoints && !has_box_coords && shape != "arrow" && !has_semantic_annotate_fields;
        if has_freehand_only_fields || is_pure_drawing_shape || is_freehand_endpoints {
            return Some(validate_drawing_json_obj(&shape, obj));
        }
    }

    match kind.as_str() {
        "rectangle" | "rect" | "box" | "circle" | "arc" | "line" | "arrow"
        | "text1" | "label" | "background" | "bg" | "erase" | "selection" => {
            return Some(validate_drawing_json_obj(&kind, obj));
        }
        "clear" => {
            if !obj.contains_key("mark_id") {
                return Some(validate_drawing_json_obj(&kind, obj));
            }
        }
        "polyline" => {
            let has_drawing_fields = obj.contains_key("color")
                || obj.contains_key("size")
                || obj.contains_key("strokeWidth")
                || obj.contains_key("stroke_width")
                || obj.contains_key("speed")
                || obj.contains_key("label");
            let has_stroke_fields = obj.contains_key("smooth")
                || obj.contains_key("duration_ms")
                || obj.contains_key("hold_end_ms")
                || obj.contains_key("button");
            if has_drawing_fields || !has_stroke_fields {
                return Some(validate_drawing_json_obj("polyline", obj));
            }
        }
        _ => {}
    }
    None
}

fn validate_drawing_json_obj(prim: &str, obj: &serde_json::Map<String, Value>) -> Result<Value, String> {
    let label_opt = match obj.get("label") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            if trimmed.is_empty() {
                None
            } else if !valid_text(trimmed, 2000) {
                return Err("label 包含非法字符、凭据或长度超限。".into());
            } else {
                Some(trimmed.to_string())
            }
        }
        Some(_) => return Err("label 必须是字符串。".into()),
    };

    let color = match obj.get("color") {
        None | Some(Value::Null) => DEFAULT_COLOR.to_string(),
        Some(Value::String(c)) => parse_color(c).ok_or_else(|| format!("无效颜色格式: {c}"))?,
        Some(_) => return Err("color 必须是字符串。".into()),
    };
    let size = match obj
        .get("size")
        .or_else(|| obj.get("strokeWidth"))
        .or_else(|| obj.get("stroke_width"))
    {
        None | Some(Value::Null) => DEFAULT_SIZE,
        Some(v) => parse_size_val(v).ok_or_else(|| "size/strokeWidth 必须是 1...32 的数值。".to_string())?,
    };
    let speed = match obj.get("speed") {
        None | Some(Value::Null) => None,
        Some(v) => Some(parse_speed_val(v).ok_or_else(|| "speed 必须是 1...10000 的数值。".to_string())?),
    };

    match prim {
        "line" => {
            let (from, to) = if let (Some(f), Some(t)) = (obj.get("from"), obj.get("to")) {
                let fp = parse_json_point(f).ok_or_else(|| "line.from 坐标无效。".to_string())?;
                let tp = parse_json_point(t).ok_or_else(|| "line.to 坐标无效。".to_string())?;
                (fp, tp)
            } else {
                let x = obj.get("x").and_then(parse_coord_val).ok_or_else(|| "line 缺少有效的 x 或 from。".to_string())?;
                let y = obj.get("y").and_then(parse_coord_val).ok_or_else(|| "line 缺少有效的 y 或 from。".to_string())?;
                let w = obj.get("w").and_then(parse_coord_val).ok_or_else(|| "line 缺少有效的 w 或 to。".to_string())?;
                let h = obj.get("h").and_then(parse_coord_val).ok_or_else(|| "line 缺少有效的 h 或 to。".to_string())?;
                if (w == 0 && h == 0) || x as u32 + w as u32 > 1000 || y as u32 + h as u32 > 1000 {
                    return Err("line 坐标越界或长度无效。".into());
                }
                ((x, y), (x + w, y + h))
            };
            Ok(json!({
                "type": "drawing",
                "primitive": "line",
                "from": { "x": from.0, "y": from.1 },
                "to": { "x": to.0, "y": to.1 },
                "color": color,
                "size": size,
                "speed": speed
            }))
        }
        "arrow" => {
            let (from, to) = if let (Some(f), Some(t)) = (obj.get("from"), obj.get("to")) {
                let fp = parse_json_point(f).ok_or_else(|| "arrow.from 坐标无效。".to_string())?;
                let tp = parse_json_point(t).ok_or_else(|| "arrow.to 坐标无效。".to_string())?;
                (fp, tp)
            } else {
                let x = obj.get("x").and_then(parse_coord_val).ok_or_else(|| "arrow 缺少有效的 x 坐标。".to_string())?;
                let y = obj.get("y").and_then(parse_coord_val).ok_or_else(|| "arrow 缺少有效的 y 坐标。".to_string())?;
                let w_opt = match obj.get("w") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(parse_coord_val(v).ok_or_else(|| "arrow.w 坐标无效。".to_string())?),
                };
                let h_opt = match obj.get("h") {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(parse_coord_val(v).ok_or_else(|| "arrow.h 坐标无效。".to_string())?),
                };
                let w = w_opt.unwrap_or(0);
                let h = h_opt.unwrap_or(0);
                if w > 0 || h > 0 {
                    if x as u32 + w as u32 > 1000 || y as u32 + h as u32 > 1000 {
                        return Err("arrow 坐标越界。".into());
                    }
                    ((x, y), (x + w, y + h))
                } else {
                    let fx = if x < 44 { (x + 32).min(1000) } else { x - 32 };
                    let fy = if y < 44 { (y + 32).min(1000) } else { y - 32 };
                    ((fx, fy), (x, y))
                }
            };
            let mut out = json!({
                "type": "drawing",
                "primitive": "arrow",
                "from": { "x": from.0, "y": from.1 },
                "to": { "x": to.0, "y": to.1 },
                "color": color,
                "size": size,
                "speed": speed
            });
            if let Some(lbl) = label_opt {
                out["label"] = json!(lbl);
            }
            Ok(out)
        }
        "polyline" => {
            let arr = obj
                .get("points")
                .and_then(|v| v.as_array())
                .ok_or_else(|| "polyline 缺少 points 数组。".to_string())?;
            if !(2..=64).contains(&arr.len()) {
                return Err("polyline 需要 2 到 64 个坐标点。".into());
            }
            let mut pts = Vec::with_capacity(arr.len());
            for item in arr {
                let (px, py) = parse_json_point(item).ok_or_else(|| "polyline 点坐标无效。".to_string())?;
                pts.push(json!({ "x": px, "y": py }));
            }
            Ok(json!({
                "type": "drawing",
                "primitive": "polyline",
                "points": pts,
                "color": color,
                "size": size,
                "speed": speed
            }))
        }
        "rectangle" | "rect" | "box" => {
            let (x, y, w, h) = if let (Some(f), Some(t)) = (obj.get("from"), obj.get("to")) {
                let from = parse_json_point(f).ok_or_else(|| "rectangle.from 坐标无效。".to_string())?;
                let to = parse_json_point(t).ok_or_else(|| "rectangle.to 坐标无效。".to_string())?;
                (from.0.min(to.0), from.1.min(to.1), from.0.abs_diff(to.0), from.1.abs_diff(to.1))
            } else {
                let cx = obj.get("x").and_then(parse_coord_val).ok_or_else(|| "rectangle 缺少有效的 x 坐标。".to_string())?;
                let cy = obj.get("y").and_then(parse_coord_val).ok_or_else(|| "rectangle 缺少有效的 y 坐标。".to_string())?;
                let w_val = obj.get("w").or_else(|| obj.get("width"));
                let h_val = obj.get("h").or_else(|| obj.get("height"));
                let w_opt = match w_val {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(parse_coord_val(v).ok_or_else(|| "rectangle.w 坐标无效。".to_string())?),
                };
                let h_opt = match h_val {
                    None | Some(Value::Null) => None,
                    Some(v) => Some(parse_coord_val(v).ok_or_else(|| "rectangle.h 坐标无效。".to_string())?),
                };
                match (w_opt, h_opt) {
                    (None, None) | (Some(0), Some(0)) | (Some(0), None) | (None, Some(0)) => {
                        let x0 = cx.saturating_sub(36);
                        let y0 = cy.saturating_sub(36);
                        let x1 = (cx + 36).min(1000);
                        let y1 = (cy + 36).min(1000);
                        (x0, y0, x1 - x0, y1 - y0)
                    }
                    _ => {
                        let w = w_opt.unwrap_or(72);
                        let h = h_opt.unwrap_or(72);
                        if cx as u32 + w as u32 > 1000 || cy as u32 + h as u32 > 1000 {
                            return Err("rectangle 坐标超出 0...1000 范围。".into());
                        }
                        (cx, cy, w, h)
                    }
                }
            };
            let mut out = json!({
                "type": "drawing",
                "primitive": "rectangle",
                "x": x,
                "y": y,
                "w": w,
                "h": h,
                "color": color,
                "size": size,
                "speed": speed
            });
            if let Some(lbl) = label_opt {
                out["label"] = json!(lbl);
            }
            Ok(out)
        }
        "circle" => {
            let center = if let Some(c) = obj.get("center") {
                parse_json_point(c).ok_or_else(|| "circle.center 坐标无效。".to_string())?
            } else {
                parse_xy_pair(obj, "x", "y").ok_or_else(|| "circle 缺少有效的圆心坐标。".to_string())?
            };
            let radius = match obj.get("radius").or_else(|| obj.get("r")) {
                Some(v) if !v.is_null() => {
                    parse_radius_val(v).ok_or_else(|| "circle.radius 必须在 1...1000 之间。".to_string())?
                }
                _ => {
                    let w_opt = match obj.get("w") {
                        None | Some(Value::Null) => None,
                        Some(v) => Some(parse_coord_val(v).ok_or_else(|| "circle.w 无效。".to_string())?),
                    };
                    let h_opt = match obj.get("h") {
                        None | Some(Value::Null) => None,
                        Some(v) => Some(parse_coord_val(v).ok_or_else(|| "circle.h 无效。".to_string())?),
                    };
                    let span = w_opt.unwrap_or(0).max(h_opt.unwrap_or(0));
                    if span > 0 {
                        (f64::from(span) / 2.0).clamp(1.0, 1000.0)
                    } else {
                        36.0
                    }
                }
            };
            let mut out = json!({
                "type": "drawing",
                "primitive": "circle",
                "center": { "x": center.0, "y": center.1 },
                "radius": radius,
                "color": color,
                "size": size,
                "speed": speed
            });
            if let Some(lbl) = label_opt {
                out["label"] = json!(lbl);
            }
            Ok(out)
        }
        "arc" => {
            let center = if let Some(c) = obj.get("center") {
                parse_json_point(c).ok_or_else(|| "arc.center 坐标无效。".to_string())?
            } else {
                parse_xy_pair(obj, "x", "y").ok_or_else(|| "arc 缺少有效的圆心坐标。".to_string())?
            };
            let radius = obj
                .get("radius")
                .or_else(|| obj.get("r"))
                .and_then(parse_radius_val)
                .ok_or_else(|| "arc 缺少有效的 radius (1...1000)。".to_string())?;
            let start_angle = obj
                .get("startAngle")
                .or_else(|| obj.get("start_angle"))
                .and_then(parse_angle_val)
                .ok_or_else(|| "arc 缺少有效的 startAngle (-360...360)。".to_string())?;
            let end_angle = obj
                .get("endAngle")
                .or_else(|| obj.get("end_angle"))
                .and_then(parse_angle_val)
                .ok_or_else(|| "arc 缺少有效的 endAngle (-360...360)。".to_string())?;
            Ok(json!({
                "type": "drawing",
                "primitive": "arc",
                "center": { "x": center.0, "y": center.1 },
                "radius": radius,
                "startAngle": start_angle,
                "endAngle": end_angle,
                "color": color,
                "size": size,
                "speed": speed
            }))
        }
        "text1" | "label" => {
            let point = if let Some(p) = obj.get("point") {
                parse_json_point(p).ok_or_else(|| "text1.point 坐标无效。".to_string())?
            } else {
                parse_xy_pair(obj, "x", "y").ok_or_else(|| "text1 缺少有效的坐标。".to_string())?
            };
            let text_val = obj
                .get("text")
                .or_else(|| obj.get("label"))
                .and_then(|v| v.as_str())
                .ok_or_else(|| "text1 缺少字符串 text/label。".to_string())?
                .trim();
            if !valid_text(text_val, 2000) {
                return Err("text1 文本包含非法字符、凭据或长度超限。".into());
            }
            Ok(json!({
                "type": "drawing",
                "primitive": "text1",
                "point": { "x": point.0, "y": point.1 },
                "text": text_val,
                "color": color,
                "size": size
            }))
        }
        "background" | "bg" => {
            let mode = obj
                .get("mode")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "background 缺少 mode 字段。".to_string())?
                .to_ascii_lowercase();
            match mode.as_str() {
                "on" => {
                    let bg_color = match obj.get("color") {
                        None | Some(Value::Null) => DEFAULT_BG_COLOR.to_string(),
                        Some(Value::String(c)) => parse_color(c).ok_or_else(|| format!("无效背景颜色: {c}"))?,
                        Some(_) => return Err("background.color 必须是字符串。".into()),
                    };
                    Ok(json!({
                        "type": "drawing",
                        "primitive": "background",
                        "mode": "on",
                        "color": bg_color
                    }))
                }
                "off" | "down" | "up" => Ok(json!({
                    "type": "drawing",
                    "primitive": "background",
                    "mode": mode
                })),
                "move" => {
                    let pt = obj
                        .get("point")
                        .and_then(parse_json_point)
                        .or_else(|| parse_xy_pair(obj, "x", "y"))
                        .ok_or_else(|| "background move 缺少有效 point。".to_string())?;
                    Ok(json!({
                        "type": "drawing",
                        "primitive": "background",
                        "mode": "move",
                        "point": { "x": pt.0, "y": pt.1 }
                    }))
                }
                _ => Err(format!("无效 background mode: {mode}")),
            }
        }
        "erase" => {
            let pt = if let Some(p) = obj.get("point") {
                parse_json_point(p).ok_or_else(|| "erase.point 坐标无效。".to_string())?
            } else {
                parse_xy_pair(obj, "x", "y").ok_or_else(|| "erase 缺少有效坐标。".to_string())?
            };
            Ok(json!({
                "type": "drawing",
                "primitive": "erase",
                "point": { "x": pt.0, "y": pt.1 }
            }))
        }
        "selection" => {
            let op = obj
                .get("op")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "selection 缺少 op 字段。".to_string())?
                .to_ascii_lowercase();
            match op.as_str() {
                "copy" | "cut" => Ok(json!({
                    "type": "drawing",
                    "primitive": "selection",
                    "op": op
                })),
                "paste" => {
                    let pt = match obj.get("point") {
                        Some(Value::Null) | None => None,
                        Some(p) => Some(parse_json_point(p).ok_or_else(|| "selection.point 坐标无效。".to_string())?),
                    };
                    Ok(json!({
                        "type": "drawing",
                        "primitive": "selection",
                        "op": "paste",
                        "point": pt.map(|(x, y)| json!({ "x": x, "y": y }))
                    }))
                }
                _ => Err(format!("无效 selection op: {op}")),
            }
        }
        "clear" => Ok(json!({ "type": "drawing", "primitive": "clear" })),
        _ => Err(format!("不支持的绘图原语: {prim}")),
    }
}

fn parse_json_point(v: &Value) -> Option<(u16, u16)> {
    if let Some(o) = v.as_object() {
        return parse_xy_pair(o, "x", "y");
    }
    if let Some(arr) = v.as_array() {
        if arr.len() == 2 {
            let x = parse_coord_val(&arr[0])?;
            let y = parse_coord_val(&arr[1])?;
            return Some((x, y));
        }
    }
    None
}

fn parse_xy_pair(o: &serde_json::Map<String, Value>, kx: &str, ky: &str) -> Option<(u16, u16)> {
    let x = parse_coord_val(o.get(kx)?)?;
    let y = parse_coord_val(o.get(ky)?)?;
    Some((x, y))
}

fn parse_coord_val(v: &Value) -> Option<u16> {
    let f = match v {
        Value::Number(n) => n.as_f64()?,
        Value::String(s) => s.trim().parse::<f64>().ok()?,
        _ => return None,
    };
    if !f.is_finite() || f < 0.0 || f > 1000.0 || f.fract() != 0.0 {
        return None;
    }
    Some(f as u16)
}

fn parse_size_val(v: &Value) -> Option<f64> {
    let f = v.as_f64()?;
    if f.is_finite() && (1.0..=32.0).contains(&f) {
        Some(f)
    } else {
        None
    }
}

fn parse_speed_val(v: &Value) -> Option<f64> {
    let f = v.as_f64()?;
    if f.is_finite() && (1.0..=10000.0).contains(&f) {
        Some(f)
    } else {
        None
    }
}

fn parse_radius_val(v: &Value) -> Option<f64> {
    let f = v.as_f64()?;
    if f.is_finite() && (1.0..=1000.0).contains(&f) {
        Some(f)
    } else {
        None
    }
}

fn parse_angle_val(v: &Value) -> Option<f64> {
    let f = v.as_f64()?;
    if f.is_finite() && (-360.0..=360.0).contains(&f) {
        Some(f)
    } else {
        None
    }
}

fn parse_line_dsl(s: &str) -> Value {
    let mut commands = Vec::new();
    let mut repaired = false;
    let mut saw_executable = false;
    let mut lines_iter = s.lines().peekable();
    while let Some(raw_line) = lines_iter.next() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with("```") {
            continue;
        }
        if line.starts_with('{') {
            let mut buf = String::from(line);
            while !json_braces_balanced(&buf) {
                let Some(next_raw) = lines_iter.next() else { break };
                let next_trimmed = next_raw.trim();
                if next_trimmed.starts_with("```") {
                    break;
                }
                buf.push('\n');
                buf.push_str(next_trimmed);
            }
            let one = parse_json_object(buf.as_bytes());
            if one.get("error").is_some() {
                return one;
            }
            if one.get("repaired").and_then(|v| v.as_bool()) == Some(true) {
                repaired = true;
            }
            if let Some(arr) = one.get("commands").and_then(|v| v.as_array()) {
                for item in arr {
                    if matches!(item.get("type").and_then(|t| t.as_str()), Some("action" | "drawing")) {
                        saw_executable = true;
                    }
                    commands.push(item.clone());
                }
            }
            continue;
        }
        match parse_single_dsl_line(line) {
            Ok(cmd) => {
                saw_executable = true;
                commands.push(cmd);
            }
            Err(e) => {
                // Allow a non-ASCII natural-language spoken preamble line only when accompanied by a valid DSL/JSON command
                let has_more = lines_iter.peek().is_some();
                if !line.is_ascii() && (has_more || saw_executable) && clean(line, 160) && !secret(line) {
                    commands.push(json!({ "type": "speech", "text": line }));
                } else {
                    return err_json(&e);
                }
            }
        }
    }
    if commands.is_empty() || !saw_executable {
        return err_json("未找到有效指令。");
    }
    json!({ "commands": commands, "repaired": repaired })
}

fn json_braces_balanced(s: &str) -> bool {
    let bytes = s.as_bytes();
    let mut depth: i32 = 0;
    let mut in_str = false;
    let mut esc = false;
    let mut saw_open = false;
    for &b in bytes {
        if in_str {
            if esc {
                esc = false;
            } else if b == b'\\' {
                esc = true;
            } else if b == b'"' {
                in_str = false;
            }
            continue;
        }
        match b {
            b'"' => in_str = true,
            b'{' => {
                depth += 1;
                saw_open = true;
            }
            b'}' => {
                depth -= 1;
                if saw_open && depth == 0 {
                    return true;
                }
            }
            _ => {}
        }
    }
    false
}

fn split_first_word(s: &str) -> (&str, &str) {
    let s = s.trim();
    match s.find(|c: char| c.is_whitespace()) {
        Some(idx) => (&s[..idx], s[idx..].trim_start()),
        None => (s, ""),
    }
}

fn strip_prefix_ignore_ascii_case<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    if !s.is_char_boundary(prefix.len()) {
        return None;
    }
    let head = s.as_bytes().get(..prefix.len())?;
    if head.eq_ignore_ascii_case(prefix.as_bytes()) {
        Some(&s[prefix.len()..])
    } else {
        None
    }
}

fn parse_single_dsl_line(line: &str) -> Result<Value, String> {
    let mut cur = line.trim();
    let mut forced_draw = false;
    if let Some(rest) = strip_prefix_ignore_ascii_case(cur, "computer.") {
        cur = rest.trim_start();
    } else {
        let (first, rest) = split_first_word(cur);
        if first.eq_ignore_ascii_case("draw") && !rest.is_empty() {
            forced_draw = true;
            cur = rest;
        }
    }

    let (raw_verb, raw_rest) = split_first_word(cur);
    let (verb, rest_owned): (String, String) = if let Some(tail) = strip_prefix_ignore_ascii_case(raw_verb, "scroll")
        .filter(|t| !t.is_empty() && (t.starts_with('+') || t.starts_with('-') || t.as_bytes()[0].is_ascii_digit()))
    {
        let combined = if raw_rest.is_empty() {
            tail.to_string()
        } else {
            format!("{tail} {raw_rest}")
        };
        ("scroll".to_string(), combined)
    } else if let Some(tail) = strip_prefix_ignore_ascii_case(raw_verb, "sleep")
        .filter(|t| !t.is_empty() && t.as_bytes()[0].is_ascii_digit())
    {
        let combined = if raw_rest.is_empty() {
            tail.to_string()
        } else {
            format!("{tail} {raw_rest}")
        };
        ("sleep".to_string(), combined)
    } else {
        (raw_verb.to_ascii_lowercase(), raw_rest.to_string())
    };

    let rest = rest_owned.as_str().trim();

    if forced_draw
        && !matches!(
            verb.as_str(),
            "line"
                | "polyline"
                | "rectangle"
                | "rect"
                | "box"
                | "circle"
                | "arc"
                | "arrow"
                | "text1"
                | "label"
                | "bg"
                | "background"
                | "erase"
                | "clear"
                | "clearannotations"
                | "clear_annotations"
                | "selection"
        )
    {
        return Err(format!("未知绘图指令: {verb}"));
    }

    match verb.as_str() {
        // --- Command DSL ---
        "move" => parse_move(rest),
        "click" => parse_click(rest),
        "click_element" => parse_click_element(rest),
        "double_click" => parse_simple_click(rest, "left", 2),
        "triple_click" => parse_simple_click(rest, "left", 3),
        "right_click" => parse_simple_click(rest, "right", 1),
        "middle_click" => parse_simple_click(rest, "middle", 1),
        "mouse_down" | "mousedown" => parse_mouse_button_event(rest, true),
        "mouse_up" | "mouseup" => parse_mouse_button_event(rest, false),
        "confirm" => parse_confirm(rest),
        "release" => {
            if !rest.is_empty() {
                return Err("release 不接受任何参数。".into());
            }
            wrap_action(Action::Release)
        }
        "drag" => parse_drag(rest),
        "scroll" => parse_scroll(rest),
        "type" | "text" => {
            if !clean(rest, 4096) || secret(rest) {
                return Err("text 内容不符合安全或长度限制。".into());
            }
            wrap_action(Action::Text {
                text: rest.to_string(),
            })
        }
        "key" | "hotkey" => parse_key_combo(rest),
        "sleep" => parse_sleep(rest),
        "wait" => parse_wait(rest),
        "inspect" => parse_inspect(rest),
        "open" | "activate" => {
            if rest.is_empty() {
                return Err("activate 需要应用名称。".into());
            }
            wrap_action(Action::Activate {
                app: rest.to_string(),
            })
        }
        "search" => {
            if rest.is_empty() {
                return Err("search 需要搜索词。".into());
            }
            wrap_action(Action::Search {
                text: rest.to_string(),
                scope: None,
                site: None,
            })
        }
        "done" => {
            let summary = if rest.is_empty() {
                "已完成".to_string()
            } else {
                rest.to_string()
            };
            wrap_action(Action::Done { summary, completion: None, evidence: None, remaining: None })
        }
        "ask" => {
            if rest.is_empty() {
                return Err("ask 需要问题内容。".into());
            }
            wrap_action(Action::Ask {
                question: rest.to_string(),
                decision_required: None,
            })
        }
        "speak" => {
            if !valid_text(rest, 2000) {
                return Err("speak 内容不符合安全或长度限制。".into());
            }
            Ok(json!({ "type": "speech", "text": rest }))
        }
        "read_page" | "readpage" | "extract_page" | "capture_page" => parse_read_page(rest),
        "recall_memory" | "recall" | "memory_recall" | "query_memory" => parse_recall_memory(rest),
        "draft_from_memory" | "draft" | "compose_from_memory" => parse_draft_from_memory(rest),
        "paste_text" | "bulk_paste" => parse_paste_text(rest),
        "paste_table" | "paste_grid" | "paste_rows" => parse_paste_table(rest),

        // --- Drawing DSL ---
        "line" | "arrow" => parse_two_point_drawing(&verb, rest),
        "polyline" => parse_polyline(rest),
        "rectangle" | "rect" | "box" => parse_rectangle(rest),
        "circle" => parse_circle(rest),
        "arc" => parse_arc(rest),
        "text1" | "label" => parse_text1(rest),
        "bg" | "background" => parse_bg(rest),
        "erase" => parse_erase(rest),
        "clear" | "clearannotations" | "clear_annotations" => {
            if !rest.is_empty() {
                return Err("clear 不接受任何参数。".into());
            }
            Ok(json!({ "type": "drawing", "primitive": "clear" }))
        }
        "selection" => parse_selection(rest),

        _ => Err(format!("未知指令: {verb}")),
    }
}

fn wrap_action(mut action: Action) -> Result<Value, String> {
    action.validate().map_err(|e| e.to_string())?;
    Ok(json!({ "type": "action", "action": action }))
}

fn tokenize_ws(s: &str) -> Vec<&str> {
    s.split_whitespace().collect()
}

fn parse_u16_coord(s: &str) -> Result<u16, String> {
    let trimmed = s.trim();
    if trimmed.starts_with('+') || trimmed.starts_with('-') {
        return Err("绝对坐标不能带 + 或 - 符号。".into());
    }
    let val = trimmed
        .parse::<f64>()
        .map_err(|_| format!("无效坐标: {s}"))?;
    if !val.is_finite() || val.fract() != 0.0 || val < 0.0 || val > 1000.0 {
        return Err(format!("坐标超出 0...1000 范围: {s}"));
    }
    Ok(val as u16)
}

fn parse_i16_offset(s: &str) -> Result<i16, String> {
    let val = s
        .trim()
        .parse::<f64>()
        .map_err(|_| format!("无效偏移量: {s}"))?;
    if !val.is_finite() || val.fract() != 0.0 || val < -1000.0 || val > 1000.0 {
        return Err(format!("相对偏移超出 -1000...1000 范围: {s}"));
    }
    Ok(val as i16)
}

fn parse_abs_point_token(tok: &str) -> Result<(u16, u16), String> {
    let parts: Vec<&str> = tok.split(',').collect();
    if parts.len() != 2 {
        return Err(format!("坐标格式必须为 X,Y: {tok}"));
    }
    Ok((parse_u16_coord(parts[0])?, parse_u16_coord(parts[1])?))
}

fn parse_speed_token(tok: &str) -> Result<f64, String> {
    let raw = tok.strip_prefix('@').unwrap_or(tok);
    let val = raw
        .parse::<f64>()
        .map_err(|_| format!("无效速度参数: {tok}"))?;
    if !val.is_finite() || !(1.0..=10000.0).contains(&val) {
        return Err(format!("速度参数必须在 1...10000 之间: {tok}"));
    }
    Ok(val)
}

fn parse_move(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.is_empty() || toks.len() > 2 {
        return Err("move 格式应为 move X,Y [SPEED]".into());
    }
    let parts: Vec<&str> = toks[0].split(',').collect();
    if parts.len() != 2 {
        return Err("move 坐标格式必须为 X,Y".into());
    }
    let is_rel = parts[0].starts_with('+')
        || parts[0].starts_with('-')
        || parts[1].starts_with('+')
        || parts[1].starts_with('-');
    let speed = if toks.len() == 2 {
        Some(parse_speed_token(toks[1])?)
    } else {
        None
    };

    if is_rel {
        let dx = parse_i16_offset(parts[0])?;
        let dy = parse_i16_offset(parts[1])?;
        wrap_action(Action::Move {
            x: 0,
            y: 0,
            relative: Some(true),
            dx: Some(dx),
            dy: Some(dy),
            speed,
        })
    } else {
        let x = parse_u16_coord(parts[0])?;
        let y = parse_u16_coord(parts[1])?;
        wrap_action(Action::Move {
            x,
            y,
            relative: None,
            dx: None,
            dy: None,
            speed,
        })
    }
}

fn parse_button_token(s: &str) -> Option<String> {
    let lower = s.to_ascii_lowercase();
    match lower.as_str() {
        "left" | "right" | "middle" => Some(lower),
        _ => None,
    }
}

fn parse_click(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.is_empty() || toks.len() > 3 {
        return Err("click 格式应为 click [left|right|middle] [count] X,Y".into());
    }
    let mut idx = 0;
    let mut button = "left".to_string();
    let mut count: u8 = 1;

    if let Some(b) = parse_button_token(toks[idx]) {
        button = b;
        idx += 1;
    }
    if idx < toks.len() && !toks[idx].contains(',') {
        let c = toks[idx]
            .parse::<u8>()
            .map_err(|_| format!("无效点击次数: {}", toks[idx]))?;
        if !(1..=3).contains(&c) {
            return Err("点击次数必须在 1...3 之间。".into());
        }
        count = c;
        idx += 1;
    }
    if idx + 1 != toks.len() {
        return Err("click 缺少或存在多余的 X,Y 坐标。".into());
    }
    let (x, y) = parse_abs_point_token(toks[idx])?;
    wrap_action(Action::Click {
        x,
        y,
        count,
        button,
    })
}

fn parse_click_element(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.len() != 1 {
        return Err("click_element 需要单个控件编号 ID。".into());
    }
    let id = toks[0]
        .parse::<u16>()
        .map_err(|_| format!("无效控件编号: {}", toks[0]))?;
    wrap_action(Action::ClickElement { id })
}

fn parse_simple_click(rest: &str, button: &str, count: u8) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.len() != 1 {
        return Err("点击指令必须提供单个 X,Y 坐标。".into());
    }
    let (x, y) = parse_abs_point_token(toks[0])?;
    wrap_action(Action::Click {
        x,
        y,
        count,
        button: button.to_string(),
    })
}

fn parse_mouse_button_event(rest: &str, is_down: bool) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.is_empty() || toks.len() > 2 {
        return Err("mouse_down/mouse_up 格式应为 [left|right|middle] X,Y".into());
    }
    let (button, pt_tok) = if toks.len() == 2 {
        let Some(b) = parse_button_token(toks[0]) else {
            return Err(format!("无效鼠标按键: {}", toks[0]));
        };
        (Some(b), toks[1])
    } else {
        (None, toks[0])
    };
    let (x, y) = parse_abs_point_token(pt_tok)?;
    if is_down {
        wrap_action(Action::MouseDown { x, y, button })
    } else {
        wrap_action(Action::MouseUp { x, y, button })
    }
}

fn parse_confirm(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.len() < 2 || toks.len() > 3 {
        return Err("confirm 格式应为 confirm [left|right|middle] MS X,Y".into());
    }
    let mut idx = 0;
    let mut button = None;
    if let Some(b) = parse_button_token(toks[idx]) {
        button = Some(b);
        idx += 1;
    }
    if idx + 2 != toks.len() {
        return Err("confirm 需要按住毫秒数 MS 和 X,Y 坐标。".into());
    }
    let ms = toks[idx]
        .parse::<u32>()
        .map_err(|_| format!("无效按住时长 MS: {}", toks[idx]))?;
    let (x, y) = parse_abs_point_token(toks[idx + 1])?;
    wrap_action(Action::Confirm { x, y, ms, button })
}

fn parse_drag(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.len() < 2 || toks.len() > 3 {
        return Err("drag 格式应为 drag X1,Y1 X2,Y2 [DURATION_MS]".into());
    }
    let (x1, y1) = parse_abs_point_token(toks[0])?;
    let (x2, y2) = parse_abs_point_token(toks[1])?;
    let duration_ms = if toks.len() == 3 {
        toks[2]
            .parse::<u16>()
            .map_err(|_| format!("无效拖动时长: {}", toks[2]))?
    } else {
        300
    };
    wrap_action(Action::Drag {
        from: Point { x: x1, y: y1 },
        to: Point { x: x2, y: y2 },
        duration_ms,
    })
}

fn parse_scroll(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.is_empty() || toks.len() > 3 {
        return Err("scroll 格式应为 scroll DY[,DX] [at X,Y]".into());
    }
    let deltas: Vec<&str> = toks[0].split(',').collect();
    if deltas.is_empty() || deltas.len() > 2 {
        return Err("scroll 增量格式应为 DY[,DX]".into());
    }
    let dy = deltas[0]
        .trim()
        .parse::<i32>()
        .map_err(|_| format!("无效纵向滚动量: {}", deltas[0]))?;
    let dx = if deltas.len() == 2 {
        deltas[1]
            .trim()
            .parse::<i32>()
            .map_err(|_| format!("无效横向滚动量: {}", deltas[1]))?
    } else {
        0
    };
    let (x, y) = match toks.len() {
        1 => (500, 500),
        2 => parse_abs_point_token(toks[1])?,
        3 => {
            if !toks[1].eq_ignore_ascii_case("at") {
                return Err("scroll 目标坐标前缀应为 at".into());
            }
            parse_abs_point_token(toks[2])?
        }
        _ => unreachable!(),
    };
    wrap_action(Action::Scroll { x, y, dx, dy })
}

fn parse_key_combo(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.len() != 1 {
        return Err("key/hotkey 格式应为单一组合键，如 CMD+F".into());
    }
    let raw = toks[0];
    let mut keys: Vec<String> = if raw.contains('+') {
        raw.split('+').map(|s| s.to_string()).collect()
    } else if raw.contains('-') && raw.len() > 1 && !raw.starts_with('-') && !raw.ends_with('-') {
        raw.split('-').map(|s| s.to_string()).collect()
    } else {
        vec![raw.to_string()]
    };
    if !normalize_keys(&mut keys) {
        if keys.len() == 2
            && ((keys[0] == "CMD" && keys[1] == "W") || (keys[0] == "W" && keys[1] == "CMD"))
        {
            return wrap_action(Action::Close {
                close_target: "tab".into(),
                app: None,
            });
        }
        return Err(format!("不支持或受限的快捷键: {raw}"));
    }
    wrap_action(Action::Key { keys, hold_ms: None })
}

fn parse_read_page(rest: &str) -> Result<Value, String> {
    let mut cur = rest.trim();
    if cur.is_empty() {
        return wrap_action(Action::ReadPage {
            mode: None,
            max_screens: None,
            extract_tables: true,
            goal: None,
        });
    }
    let (first, tail) = split_first_word(cur);
    let lower = first.to_ascii_lowercase();
    let mode = if matches!(lower.as_str(), "auto" | "viewport" | "full") {
        cur = tail;
        Some(lower)
    } else {
        None
    };
    let mut max_screens: Option<u8> = None;
    if !cur.is_empty() {
        let (tok, after) = split_first_word(cur);
        if let Some(raw_val) = strip_prefix_ignore_ascii_case(tok, "max_screens=")
            .or_else(|| strip_prefix_ignore_ascii_case(tok, "max_screens:"))
        {
            let parsed = raw_val
                .trim()
                .parse::<u8>()
                .map_err(|_| format!("无效 max_screens 参数: {tok}"))?;
            max_screens = Some(parsed);
            cur = after;
        }
    }
    let goal = if cur.is_empty() {
        None
    } else {
        Some(cur.to_string())
    };
    wrap_action(Action::ReadPage {
        mode,
        max_screens,
        extract_tables: true,
        goal,
    })
}

fn parse_recall_memory(rest: &str) -> Result<Value, String> {
    let trimmed = rest.trim();
    if trimmed.is_empty() {
        return Err("recall_memory 需要查询词或引用标识。".into());
    }
    wrap_action(Action::RecallMemory {
        query: Some(trimmed.to_string()),
        page_ref: None,
        table_ref: None,
        draft_ref: None,
        section: None,
        limit: None,
    })
}

fn parse_draft_from_memory(rest: &str) -> Result<Value, String> {
    let trimmed = rest.trim();
    if trimmed.is_empty() {
        return Err("draft_from_memory 需要生成指令。".into());
    }
    wrap_action(Action::DraftFromMemory {
        instruction: trimmed.to_string(),
        page_refs: None,
        output_format: None,
        max_tokens: None,
    })
}

fn parse_paste_text(rest: &str) -> Result<Value, String> {
    let trimmed = rest.trim();
    if trimmed.is_empty() {
        return Err("paste_text 需要粘贴内容。".into());
    }
    let (first, tail) = split_first_word(trimmed);
    if !tail.is_empty() {
        if let Ok((x, y)) = parse_abs_point_token(first) {
            return wrap_action(Action::PasteText {
                x: Some(x),
                y: Some(y),
                text: Some(tail.to_string()),
                draft_ref: None,
                clear_first: None,
            });
        }
    }
    wrap_action(Action::PasteText {
        x: None,
        y: None,
        text: Some(trimmed.to_string()),
        draft_ref: None,
        clear_first: None,
    })
}

fn parse_paste_table(rest: &str) -> Result<Value, String> {
    let trimmed = rest.trim();
    if trimmed.is_empty() {
        return Err("paste_table 需要 table_ref 或 TSV 内容。".into());
    }
    let (first, tail) = split_first_word(trimmed);
    let (coords, payload) = if !tail.is_empty() {
        if let Ok((x, y)) = parse_abs_point_token(first) {
            ((Some(x), Some(y)), tail.trim())
        } else {
            ((None, None), trimmed)
        }
    } else {
        ((None, None), trimmed)
    };
    if !payload.contains('\t') && !payload.contains('\n') && payload.chars().count() <= 16 {
        wrap_action(Action::PasteTable {
            x: coords.0,
            y: coords.1,
            rows: None,
            tsv: None,
            table_ref: Some(payload.to_string()),
            include_headers: None,
        })
    } else {
        wrap_action(Action::PasteTable {
            x: coords.0,
            y: coords.1,
            rows: None,
            tsv: Some(payload.to_string()),
            table_ref: None,
            include_headers: None,
        })
    }
}

fn parse_sleep(rest: &str) -> Result<Value, String> {
    if rest.is_empty() {
        return wrap_action(Action::Wait { ms: 250 });
    }
    let toks = tokenize_ws(rest);
    if toks.len() != 1 {
        return Err("sleep 最多接受一个毫秒数参数。".into());
    }
    let raw = toks[0]
        .parse::<f64>()
        .map_err(|_| format!("无效等待时长: {}", toks[0]))?;
    if !raw.is_finite() || raw < 0.0 {
        return Err("等待时长不能为负数。".into());
    }
    let ms = raw.round().clamp(10.0, 10000.0) as u16;
    wrap_action(Action::Wait { ms })
}

fn parse_wait(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    if toks.is_empty() {
        return wrap_action(Action::Wait { ms: 400 });
    }
    if toks.len() != 1 {
        return Err("wait 最多接受一个毫秒数参数。".into());
    }
    let raw = toks[0]
        .parse::<f64>()
        .map_err(|_| format!("无效等待时长: {}", toks[0]))?;
    if !raw.is_finite() || raw < 0.0 || raw > 10000.0 || raw.fract() != 0.0 {
        return Err("wait 时长必须在 0...10000 毫秒之间。".into());
    }
    wrap_action(Action::Wait { ms: raw as u16 })
}

fn parse_inspect(rest: &str) -> Result<Value, String> {
    if rest.is_empty() {
        return wrap_action(Action::Inspect { x: 500, y: 500, w: None, h: None });
    }
    let toks = tokenize_ws(rest);
    if toks.len() != 1 {
        return Err("inspect 格式应为 inspect [X,Y]".into());
    }
    let (x, y) = parse_abs_point_token(toks[0])?;
    wrap_action(Action::Inspect { x, y, w: None, h: None })
}

// --- Drawing DSL Helpers ---

fn valid_text(s: &str, max: usize) -> bool {
    clean(s, max) && !secret(s)
}

fn reject_colon_in_tokens(tokens: &[&str]) -> Result<(), String> {
    if tokens.iter().any(|t| t.contains(':')) {
        return Err("只有 text1/label 指令允许附带 :TEXT 文本。".into());
    }
    Ok(())
}

struct DrawStyle<'a> {
    color: String,
    size: f64,
    speed: Option<f64>,
    rest: &'a [&'a str],
}

fn parse_draw_style<'a>(tokens: &'a [&'a str], allow_speed: bool) -> Result<DrawStyle<'a>, String> {
    let mut idx = 0;
    let mut color: Option<String> = None;
    let mut size: Option<f64> = None;
    let mut speed: Option<f64> = None;

    while idx < tokens.len() {
        let tok = tokens[idx];
        if tok.contains(',') || tok.contains(':') {
            break;
        }
        if tok.starts_with('@') {
            if !allow_speed || speed.is_some() {
                return Err(format!("无效或重复的速度参数: {tok}"));
            }
            speed = Some(parse_speed_token(tok)?);
            idx += 1;
            continue;
        }
        if let Some(c) = parse_color(tok) {
            if color.is_some() {
                return Err("绘图指令只能指定一个颜色。".into());
            }
            color = Some(c);
            idx += 1;
            continue;
        }
        if let Ok(sz) = tok.parse::<f64>() {
            if size.is_some() {
                return Err("绘图指令只能指定一个线宽。".into());
            }
            if !sz.is_finite() || !(1.0..=32.0).contains(&sz) {
                return Err(format!("绘图线宽必须在 1...32 之间: {tok}"));
            }
            size = Some(sz);
            idx += 1;
            continue;
        }
        return Err(format!("无法识别的绘图样式或颜色参数: {tok}"));
    }

    Ok(DrawStyle {
        color: color.unwrap_or_else(|| DEFAULT_COLOR.to_string()),
        size: size.unwrap_or(DEFAULT_SIZE),
        speed,
        rest: &tokens[idx..],
    })
}

fn parse_two_point_drawing(verb: &str, rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    let style = parse_draw_style(&toks, true)?;
    if style.rest.len() != 2 {
        return Err(format!("{verb} 需要起点和终点坐标 X1,Y1 X2,Y2"));
    }
    let (x1, y1) = parse_abs_point_token(style.rest[0])?;
    let (x2, y2) = parse_abs_point_token(style.rest[1])?;
    Ok(json!({
        "type": "drawing",
        "primitive": verb,
        "from": { "x": x1, "y": y1 },
        "to": { "x": x2, "y": y2 },
        "color": style.color,
        "size": style.size,
        "speed": style.speed
    }))
}

fn parse_polyline(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    let style = parse_draw_style(&toks, true)?;
    if !(2..=64).contains(&style.rest.len()) {
        return Err("polyline 需要 2 到 64 个坐标点。".into());
    }
    let mut pts = Vec::with_capacity(style.rest.len());
    for t in style.rest {
        let (x, y) = parse_abs_point_token(t)?;
        pts.push(json!({ "x": x, "y": y }));
    }
    Ok(json!({
        "type": "drawing",
        "primitive": "polyline",
        "points": pts,
        "color": style.color,
        "size": style.size,
        "speed": style.speed
    }))
}

fn parse_rectangle(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    let style = parse_draw_style(&toks, true)?;
    if style.rest.len() != 2 {
        return Err("rectangle/box 需要两个对角坐标 X1,Y1 X2,Y2".into());
    }
    let (x1, y1) = parse_abs_point_token(style.rest[0])?;
    let (x2, y2) = parse_abs_point_token(style.rest[1])?;
    let x = x1.min(x2);
    let y = y1.min(y2);
    let w = x1.abs_diff(x2);
    let h = y1.abs_diff(y2);
    Ok(json!({
        "type": "drawing",
        "primitive": "rectangle",
        "x": x,
        "y": y,
        "w": w,
        "h": h,
        "color": style.color,
        "size": style.size,
        "speed": style.speed
    }))
}

fn parse_radius_str(s: &str) -> Result<f64, String> {
    let r = s
        .trim()
        .parse::<f64>()
        .map_err(|_| format!("无效半径: {s}"))?;
    if !r.is_finite() || !(1.0..=1000.0).contains(&r) {
        return Err(format!("半径必须在 1...1000 之间: {s}"));
    }
    Ok(r)
}

fn parse_angle_str(s: &str) -> Result<f64, String> {
    let a = s
        .trim()
        .parse::<f64>()
        .map_err(|_| format!("无效角度: {s}"))?;
    if !a.is_finite() || !(-360.0..=360.0).contains(&a) {
        return Err(format!("角度必须在 -360...360 之间: {s}"));
    }
    Ok(a)
}

fn parse_circle(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    let style = parse_draw_style(&toks, true)?;
    let (cx, cy, r) = match style.rest.len() {
        1 => {
            let parts: Vec<&str> = style.rest[0].split(',').collect();
            if parts.len() != 3 {
                return Err("circle 需要 CX,CY R 或 CX,CY,R".into());
            }
            (
                parse_u16_coord(parts[0])?,
                parse_u16_coord(parts[1])?,
                parse_radius_str(parts[2])?,
            )
        }
        2 => {
            let (cx, cy) = parse_abs_point_token(style.rest[0])?;
            let r = parse_radius_str(style.rest[1])?;
            (cx, cy, r)
        }
        _ => return Err("circle 参数数量不正确。".into()),
    };
    Ok(json!({
        "type": "drawing",
        "primitive": "circle",
        "center": { "x": cx, "y": cy },
        "radius": r,
        "color": style.color,
        "size": style.size,
        "speed": style.speed
    }))
}

fn parse_arc(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    let style = parse_draw_style(&toks, true)?;
    let mut flat: Vec<&str> = Vec::new();
    for tok in style.rest {
        for sub in tok.split(',') {
            if !sub.trim().is_empty() {
                flat.push(sub.trim());
            }
        }
    }
    if flat.len() != 5 {
        return Err("arc 需要 5 个参数: CX,CY,R,START_DEG,END_DEG".into());
    }
    let cx = parse_u16_coord(flat[0])?;
    let cy = parse_u16_coord(flat[1])?;
    let r = parse_radius_str(flat[2])?;
    let start_deg = parse_angle_str(flat[3])?;
    let end_deg = parse_angle_str(flat[4])?;
    Ok(json!({
        "type": "drawing",
        "primitive": "arc",
        "center": { "x": cx, "y": cy },
        "radius": r,
        "startAngle": start_deg,
        "endAngle": end_deg,
        "color": style.color,
        "size": style.size,
        "speed": style.speed
    }))
}

fn parse_text1(rest: &str) -> Result<Value, String> {
    let Some(colon_idx) = rest.find(':') else {
        return Err("text1/label 必须包含 X,Y:TEXT。".into());
    };
    let head = rest[..colon_idx].trim();
    let text = rest[colon_idx + 1..].trim();
    if !valid_text(text, 2000) {
        return Err("text1/label 文本包含非法字符、凭据或长度超限。".into());
    }
    let toks = tokenize_ws(head);
    let style = parse_draw_style(&toks, false)?;
    if style.rest.len() != 1 {
        return Err("text1/label 需要单个坐标 X,Y。".into());
    }
    let (x, y) = parse_abs_point_token(style.rest[0])?;
    Ok(json!({
        "type": "drawing",
        "primitive": "text1",
        "point": { "x": x, "y": y },
        "text": text,
        "color": style.color,
        "size": style.size
    }))
}

fn parse_bg(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    if toks.is_empty() {
        return Err("bg 需要子命令: on/off/move/down/up".into());
    }
    let sub = toks[0].to_ascii_lowercase();
    match sub.as_str() {
        "on" => {
            if toks.len() > 2 {
                return Err("bg on 最多接受一个颜色参数。".into());
            }
            let color = if toks.len() == 2 {
                parse_color(toks[1]).ok_or_else(|| format!("无效颜色: {}", toks[1]))?
            } else {
                DEFAULT_BG_COLOR.to_string()
            };
            Ok(json!({
                "type": "drawing",
                "primitive": "background",
                "mode": "on",
                "color": color
            }))
        }
        "off" | "down" | "up" | "lift" => {
            if toks.len() != 1 {
                return Err(format!("bg {sub} 不接受额外参数。"));
            }
            let mode = if sub == "lift" { "up" } else { sub.as_str() };
            Ok(json!({
                "type": "drawing",
                "primitive": "background",
                "mode": mode
            }))
        }
        "move" => {
            if toks.len() != 2 {
                return Err("bg move 需要坐标 X,Y".into());
            }
            let (x, y) = parse_abs_point_token(toks[1])?;
            Ok(json!({
                "type": "drawing",
                "primitive": "background",
                "mode": "move",
                "point": { "x": x, "y": y }
            }))
        }
        _ => Err(format!("未知 bg 子命令: {sub}")),
    }
}

fn parse_erase(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    if toks.len() != 1 {
        return Err("erase 需要坐标 X,Y".into());
    }
    let (x, y) = parse_abs_point_token(toks[0])?;
    Ok(json!({
        "type": "drawing",
        "primitive": "erase",
        "point": { "x": x, "y": y }
    }))
}

fn parse_selection(rest: &str) -> Result<Value, String> {
    let toks = tokenize_ws(rest);
    reject_colon_in_tokens(&toks)?;
    if toks.is_empty() {
        return Err("selection 需要子命令: copy/cut/paste".into());
    }
    let op = toks[0].to_ascii_lowercase();
    match op.as_str() {
        "copy" | "cut" => {
            if toks.len() != 1 {
                return Err(format!("selection {op} 不接受额外参数。"));
            }
            Ok(json!({
                "type": "drawing",
                "primitive": "selection",
                "op": op
            }))
        }
        "paste" => {
            if toks.len() > 2 {
                return Err("selection paste 最多接受一个坐标 X,Y".into());
            }
            let pt = if toks.len() == 2 {
                let (x, y) = parse_abs_point_token(toks[1])?;
                Some(json!({ "x": x, "y": y }))
            } else {
                None
            };
            Ok(json!({
                "type": "drawing",
                "primitive": "selection",
                "op": "paste",
                "point": pt
            }))
        }
        _ => Err(format!("未知 selection 子命令: {op}")),
    }
}
