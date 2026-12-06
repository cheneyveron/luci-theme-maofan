'use strict';
'require view';
'require rpc';
'require ui';
'require maofan.dashboard as dashboard';

var snapshot = rpc.declare({
	object: 'maofan',
	method: 'snapshot',
	params: ['history'],
	expect: {}
});

var connections = rpc.declare({
	object: 'maofan',
	method: 'connections',
	params: ['ip', 'proto', 'state', 'q', 'limit'],
	expect: {}
});

var deviceSave = rpc.declare({
	object: 'maofan',
	method: 'device_save',
	params: ['mac', 'name', 'icon', 'access'],
	expect: {}
});

var staticIpGet = rpc.declare({
	object: 'maofan',
	method: 'static_ip_get',
	params: ['mac'],
	expect: {}
});

var staticIpSave = rpc.declare({
	object: 'maofan',
	method: 'static_ip_save',
	params: ['mac', 'action', 'ip', 'name', 'gateway_mode', 'dns_mode', 'dns'],
	expect: {}
});

var settingsSave = rpc.declare({
	object: 'maofan',
	method: 'settings_save',
	params: ['wan', 'nav_layout', 'temp_layout', 'brand_title', 'wallpaper_mode', 'update_check'],
	expect: {}
});

var upgradeStart = rpc.declare({
	object: 'maofan',
	method: 'upgrade_start',
	params: ['use_mirror', 'target'],
	expect: {}
});

var upgradeStatus = rpc.declare({
	object: 'maofan',
	method: 'upgrade_status',
	expect: {}
});

var nat = rpc.declare({
	object: 'maofan',
	method: 'nat_start',
	expect: {}
});

var sessionAccess = rpc.declare({
	object: 'session',
	method: 'access',
	params: ['scope', 'object', 'function'],
	expect: { '': {} }
});

// Methods gated by separate ACL groups (see rpcd acl.d/luci-app-maofan.json).
var GATED_METHODS = {
	device_save: 'luci-app-maofan',
	settings_save: 'luci-app-maofan',
	static_ip_save: 'luci-app-maofan-network',
	upgrade_start: 'luci-app-maofan-upgrade',
	nat_start: 'luci-app-maofan-nat'
};

// Resolves to false only when rpcd explicitly reports the method as denied;
// unknown results (probe unavailable) stay permissive and are handled at
// call time instead. root has '*' and is always allowed.
function probeAccess(method) {
	return L.resolveDefault(sessionAccess('ubus', 'maofan', method), null).then(function(res) {
		return !(res && res.access === false);
	});
}

function isPermissionError(e) {
	var msg = String((e && e.message) || e || '');
	return /ubus code 6\b|permission denied|access denied|权限/i.test(msg);
}

// Turns an rpcd "permission denied" rejection into a readable message.
function guardCall(method, fn) {
	return function() {
		return Promise.resolve(fn.apply(this, arguments)).catch(function(e) {
			if (isPermissionError(e))
				throw new Error('当前登录账号没有执行此操作的权限（需要 ACL 组 ' + GATED_METHODS[method] + '），请使用 root 登录或在 /etc/config/rpcd 中授权');
			throw e;
		});
	};
}

var reboot = rpc.declare({
	object: 'system',
	method: 'reboot',
	expect: {}
});

function hasMenuPath(tree, path) {
	if (!tree || typeof tree !== 'object' || !path)
		return false;
	var parts = String(path).split('/');
	var node = tree;
	for (var i = 0; i < parts.length; i++) {
		if (!node || !node.children || !node.children[parts[i]])
			return false;
		node = node.children[parts[i]];
	}
	return true;
}

function resolveMenuUrl(tree, candidates, fallback) {
	var picked = fallback;
	if (tree && Array.isArray(candidates)) {
		for (var i = 0; i < candidates.length; i++) {
			if (hasMenuPath(tree, candidates[i])) {
				picked = candidates[i];
				break;
			}
		}
	}
	return (typeof L !== 'undefined' && L.url) ? L.url(picked) : ('/cgi-bin/luci/' + picked);
}

return view.extend({
	load: function() {
		var menuP = (ui && ui.menu && typeof ui.menu.load === 'function')
			? ui.menu.load().catch(function() { return null; })
			: Promise.resolve(null);
		var methods = Object.keys(GATED_METHODS);
		var accessP = Promise.all(methods.map(probeAccess)).then(function(list) {
			var acl = {};
			methods.forEach(function(m, i) { acl[m] = list[i]; });
			return acl;
		});
		return Promise.all([menuP, accessP]);
	},
	render: function(loaded) {
		var menuTree = loaded ? loaded[0] : null;
		var acl = (loaded && loaded[1]) || {};
		function allowed(method) {
			return acl[method] !== false;
		}
		var root = E('div', { 'id': 'maofan-root' });
		dashboard.mount(root, {
			snapshot: function(includeHistory) {
				return snapshot(!!includeHistory);
			},
			connections: function(opts) {
				opts = opts || {};
				return connections(
					opts.ip || '',
					opts.proto || '',
					opts.state || '',
					opts.q || '',
					opts.limit || 200
				);
			},
			deviceSave: allowed('device_save') ? guardCall('device_save', function(mac, name, icon, access) {
				return deviceSave(mac || '', name || '', icon || 'auto', access || 'auto');
			}) : null,
			staticIpGet: function(mac) {
				return staticIpGet(mac || '');
			},
			staticIpSave: allowed('static_ip_save') ? guardCall('static_ip_save', function(opts) {
				opts = opts || {};
				return staticIpSave(
					opts.mac || '',
					opts.action || 'save',
					opts.ip || '',
					opts.name || '',
					opts.gateway_mode || 'inherit',
					opts.dns_mode || 'inherit',
					opts.dns || ''
				);
			}) : null,
			// Absent fields are sent as undefined (dropped from the JSON-RPC
			// request) so settings_save keeps their current UCI values.
			settingsSave: allowed('settings_save') ? guardCall('settings_save', function(opts) {
				opts = opts || {};
				return settingsSave(
					opts.wan != null ? String(opts.wan) : undefined,
					opts.nav_layout != null ? (opts.nav_layout === 'top' ? 'top' : 'side') : undefined,
					opts.temp_layout != null ? (opts.temp_layout === 'stack' ? 'stack' : 'grid') : undefined,
					opts.brand_title != null ? String(opts.brand_title) : undefined,
					opts.wallpaper_mode != null ? String(opts.wallpaper_mode) : undefined,
					opts.update_check != null ? opts.update_check !== false : undefined
				);
			}) : null,
			dhcpUrl: resolveMenuUrl(menuTree, ['admin/network/dhcp'], 'admin/network/dhcp'),
			deviceGatewayUrl: resolveMenuUrl(menuTree, ['admin/network/device-gateway'], 'admin/network/device-gateway'),
			urls: {
				wireless: resolveMenuUrl(menuTree, ['admin/network/wireless'], 'admin/network/wireless'),
				network: resolveMenuUrl(menuTree, ['admin/network/network'], 'admin/network/network'),
				firewall: resolveMenuUrl(menuTree, ['admin/network/firewall'], 'admin/network/firewall'),
				syslog: resolveMenuUrl(menuTree, ['admin/status/logs/syslog', 'admin/status/logs', 'admin/status/syslog'], 'admin/status/syslog'),
				software: resolveMenuUrl(menuTree, ['admin/system/package-manager', 'admin/system/opkg'], 'admin/system/package-manager')
			},
			upgradeStart: allowed('upgrade_start') ? guardCall('upgrade_start', function(opts) {
				opts = opts || {};
				return upgradeStart(opts.use_mirror === true, opts.target ? String(opts.target) : '');
			}) : null,
			upgradeStatus: function() {
				return upgradeStatus();
			},
			nat: allowed('nat_start') ? guardCall('nat_start', nat) : null,
			reboot: function() {
				return new Promise(function(resolve, reject) {
					ui.showModal('重启路由器', [
						E('p', {}, '重启期间网络会暂时断开，确定继续吗？'),
						E('div', { 'class': 'right' }, [
							E('button', {
								'class': 'btn',
								'click': function() {
									ui.hideModal();
									resolve(false);
								}
							}, '取消'),
							E('button', {
								'class': 'btn cbi-button-negative',
								'click': function() {
									ui.hideModal();
									reboot().then(function() {
										ui.awaitReconnect();
										resolve(true);
									}, reject);
								}
							}, '确定重启')
						])
					]);
				});
			}
		});
		return root;
	},
	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
