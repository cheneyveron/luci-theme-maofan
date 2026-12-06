'use strict';
import * as fs from 'fs';
import { cursor } from 'uci';

function reply(obj) {
	print(sprintf('%J\n', obj));
	exit(0);
}

let raw = '';
try {
	if (fs.stdin && !fs.stdin.isatty())
		raw = fs.stdin.read(4096) ?? '';
} catch (e) {}

let req = null;
try {
	req = length(trim(raw)) ? json(raw) : {};
} catch (e) {
	reply({ ok: false, error: '请求格式无效' });
}

if (type(req) != 'object')
	reply({ ok: false, error: '请求参数无效' });

// Partial update: only fields present in the request are validated and
// written; absent fields keep their current UCI values.
let cfg = cursor();
function cur(opt, dflt) {
	let v = cfg.get('maofan', 'main', opt);
	return (v == null) ? dflt : trim('' + v);
}

let prev_wan = cur('wan', 'auto') || 'auto';
let prev_wp = lc(cur('wallpaper_mode', 'bing')) || 'bing';

let wan_val = prev_wan;
let nav_layout = (lc(cur('nav_layout', 'side')) == 'top') ? 'top' : 'side';
let temp_layout = (lc(cur('temp_layout', 'grid')) == 'stack') ? 'stack' : 'grid';
let raw_brand = cur('brand_title', '');
let wp_mode = prev_wp;
let upd_val = (cur('update_check', '1') == '0') ? '0' : '1';
let changes = {};

// Validate wan setting: 'auto' or comma/space-separated interface names
if (req.wan != null) {
	let raw_wan = trim('' + req.wan);
	wan_val = 'auto';
	if (length(raw_wan) && lc(raw_wan) != 'auto') {
		let parts = split(raw_wan, /[ \t\r\n,]+/);
		let clean = [];
		let seen = {};
		for (let p in parts) {
			if (!length(p))
				continue;
			if (!match(p, /^[A-Za-z0-9_]{1,32}$/))
				reply({ ok: false, error: '接口名称不合法：' + p });
			if (!seen[p]) {
				seen[p] = true;
				push(clean, p);
			}
		}
		if (length(clean) > 8)
			reply({ ok: false, error: '监控接口数量不能超过 8 个' });
		if (length(clean))
			wan_val = join(',', clean);
	}
	changes.wan = wan_val;
}

// Validate nav_layout ('side' or 'top')
if (req.nav_layout != null) {
	nav_layout = (lc(trim('' + req.nav_layout)) == 'top') ? 'top' : 'side';
	changes.nav_layout = nav_layout;
}

// Validate temp_layout ('grid' or 'stack')
if (req.temp_layout != null) {
	temp_layout = (lc(trim('' + req.temp_layout)) == 'stack') ? 'stack' : 'grid';
	changes.temp_layout = temp_layout;
}

// Validate brand_title (plain text, max 48 bytes, no control/markup/quote chars)
if (req.brand_title != null) {
	raw_brand = trim('' + req.brand_title);
	raw_brand = trim(replace(raw_brand, /[[:cntrl:]<>"'&`]/g, ''));
	if (length(raw_brand) > 48)
		raw_brand = substr(raw_brand, 0, 48);
	changes.brand_title = raw_brand;
}

// Validate wallpaper_mode
if (req.wallpaper_mode != null) {
	let m = lc(trim('' + req.wallpaper_mode));
	if (!(m in ['bing', 'local', 'gradient', 'custom']))
		reply({ ok: false, error: '壁纸模式无效：' + m });
	wp_mode = m;
	changes.wallpaper_mode = wp_mode;
}

// Validate update_check
if (req.update_check != null) {
	upd_val = (req.update_check === false || req.update_check === 0 || req.update_check === '0') ? '0' : '1';
	changes.update_check = upd_val;
}

if (!cfg.get('maofan', 'main'))
	cfg.set('maofan', 'main', 'main');

for (let k, v in changes)
	cfg.set('maofan', 'main', k, v);

if (!cfg.commit('maofan'))
	reply({ ok: false, error: '保存配置失败，请检查只读文件系统或权限' });

// If uplink interface changed, reset cached NAT/history and restart collector asynchronously
let need_restart = (prev_wan != wan_val || prev_wp != wp_mode);
if (prev_wan != wan_val) {
	try { fs.unlink('/tmp/maofan-nat.json'); } catch (e) {}
}
if (need_restart) {
	system('/bin/sh -c \'(/etc/init.d/maofan-collector restart >/dev/null 2>&1) </dev/null >/dev/null 2>&1 &\'');
}

reply({
	ok: true,
	restarted: need_restart,
	settings: {
		wan: wan_val,
		nav_layout: nav_layout,
		temp_layout: temp_layout,
		brand_title: raw_brand,
		wallpaper_mode: wp_mode,
		update_check: upd_val == '1'
	}
});
