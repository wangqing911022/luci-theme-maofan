'use strict';
// PON 光模块信息采集（参考 luci-app-systemmon 的 pon.sh 实现）
//
// 优先级：
//   1. UCI 自定义命令 maofan.main.pon_command
//   2. airoha-ponctl status --json（Airoha PON 固件自带）
//   3. ethtool -m <maofan.main.pon_sfp_iface>（SFP DDM）
//   4. /sys/class/hwmon 下名字含 sfp/optic/pon/xpon 的传感器
//
// 结果缓存 10 秒，避免每次 snapshot 轮询都调用 ponctl。

import * as fs from 'fs';

const CACHE_PATH = '/tmp/maofan-pon.json';
const CACHE_TTL = 10;

function run(cmd) {
	try {
		let p = fs.popen(cmd, 'r');
		if (!p)
			return '';
		let out = p.read('all') ?? '';
		p.close();
		return out;
	} catch (e) {
		return '';
	}
}

function cfg_str(cfg, key, def) {
	let v = null;
	try {
		v = cfg.get('maofan', 'main', key);
	} catch (e) {}
	if (v == null)
		return def;
	return '' + v;
}

function to_num(v) {
	if (v == null || type(v) == 'bool')
		return null;
	if (type(v) == 'int' || type(v) == 'double')
		return v;
	let s = trim('' + v);
	let m = match(s, /^[+-]?[0-9]+(\.[0-9]+)?/);
	if (!m)
		return null;
	return +m[0];
}

function to_str(v) {
	if (v == null)
		return '';
	let t = type(v);
	if (t == 'string')
		return trim(v);
	if (t == 'int' || t == 'double' || t == 'bool')
		return '' + v;
	return '';
}

function file_num(path) {
	let raw = fs.readfile(path);
	if (raw == null)
		return null;
	return to_num(trim(raw));
}

function with_timeout(cmd) {
	let t = trim(run('command -v timeout 2>/dev/null'));
	return (length(t) ? t + ' 5 ' : '') + cmd;
}

function shell_quote(s) {
	return "'" + replace(s, /'/g, "'\\''") + "'";
}

function state_text(state) {
	if (state == 'O1') return '初始化';
	if (state == 'O2') return '待机';
	if (state == 'O3') return '测距';
	if (state == 'O4') return '请求配置';
	if (state == 'O5') return '工作正常';
	if (state == 'O6') return '失步';
	if (state == 'O7') return '紧急停用';
	return '';
}

function lifecycle_text(life) {
	let s = lc(to_str(life));
	if (s == 'operational' || s == 'ready' || s == 'up' || s == 'online')
		return '工作正常';
	if (s == 'wait-optical-signal' || s == 'wait_optical_signal' || s == 'no-signal' || s == 'no_signal')
		return '等待光信号';
	if (s == 'stopped' || s == 'stop')
		return 'PON 已停止';
	if (s == 'down' || s == 'idle' || s == 'offline' || s == 'disabled')
		return '链路未建立';
	return '';
}

function ponctl_path() {
	for (let b in ['/usr/sbin/ponctl', '/usr/bin/ponctl',
			'/usr/sbin/airoha-ponctl', '/usr/bin/airoha-ponctl',
			'/usr/sbin/xponctl', '/usr/bin/xponctl']) {
		if (fs.access(b))
			return b;
	}
	for (let name in ['ponctl', 'airoha-ponctl', 'xponctl']) {
		let p = trim(run('command -v ' + name + ' 2>/dev/null'));
		if (length(p))
			return p;
	}
	return null;
}

// 有些固件会在 JSON 前后打印日志，截取第一个 { 到最后一个 } 再解析
function json_object(raw) {
	let s = trim(raw);
	let a = index(s, '{');
	if (a < 0)
		return null;
	let b = -1;
	for (let i = length(s) - 1; i >= a; i--) {
		if (substr(s, i, 1) == '}') {
			b = i;
			break;
		}
	}
	if (b <= a)
		return null;
	try {
		return json(substr(s, a, b - a + 1));
	} catch (e) {
		return null;
	}
}

// 在嵌套对象/数组中按 key 名递归查找（不同固件的 ponctl JSON 层级不一致）
function find_key(obj, name, depth) {
	if (obj == null || depth > 8)
		return null;
	let t = type(obj);
	if (t == 'object') {
		for (let k, v in obj) {
			if (k == name)
				return v;
			let r = find_key(v, name, depth + 1);
			if (r != null)
				return r;
		}
	} else if (t == 'array') {
		for (let v in obj) {
			let r = find_key(v, name, depth + 1);
			if (r != null)
				return r;
		}
	}
	return null;
}

function find_first(obj, names) {
	for (let n in names) {
		let v = find_key(obj, n, 0);
		if (v != null)
			return v;
	}
	return null;
}

function from_command(cmd) {
	if (!length(cmd))
		return null;
	let out = run(with_timeout('sh -c ' + shell_quote(cmd)) + ' 2>/dev/null');
	if (!length(trim(out)))
		return null;
	let res = {
		source: 'custom',
		device: '',
		state: '',
		lifecycle: '',
		mode: '',
		temp: null,
		rx: null,
		tx: null,
		voltage: null,
		bias: null,
		onu_id: null,
		serial: ''
	};
	for (let line in split(out, '\n')) {
		let idx = index(line, '=');
		if (idx < 0)
			continue;
		let k = lc(trim(substr(line, 0, idx)));
		let v = trim(substr(line, idx + 1));
		if (k == 'temp' || k == 'temperature')
			res.temp = to_num(v);
		else if (k == 'rx' || k == 'rx_dbm' || k == 'rx_power' || k == 'rxpower')
			res.rx = to_num(v);
		else if (k == 'tx' || k == 'tx_dbm' || k == 'tx_power' || k == 'txpower')
			res.tx = to_num(v);
		else if (k == 'state' || k == 'status')
			res.state = v;
		else if (k == 'lifecycle')
			res.lifecycle = v;
		else if (k == 'mode')
			res.mode = v;
		else if (k == 'serial' || k == 'sn')
			res.serial = v;
		else if (k == 'onu_id' || k == 'onuid')
			res.onu_id = to_num(v);
		else if (k == 'device')
			res.device = v;
	}
	if (res.temp == null && res.rx == null && res.tx == null && !length(res.state) && !length(res.lifecycle))
		return null;
	return res;
}

function from_ponctl(cfg) {
	let bin = ponctl_path();
	if (!bin)
		return null;

	let dev = trim(cfg_str(cfg, 'pon_device', ''));
	if (!length(dev)) {
		let list = run(with_timeout(bin + ' list 2>/dev/null'));
		for (let line in split(list, '\n')) {
			let m = match(trim(line), /^device\s*[=:]\s*(\S+)/);
			if (m) {
				dev = m[1];
				break;
			}
		}
		if (!length(dev)) {
			for (let line in split(list, '\n')) {
				let l = trim(line);
				if (match(l, /^[A-Za-z][A-Za-z0-9_.:-]*$/)) {
					dev = l;
					break;
				}
			}
		}
	}
	if (length(dev) && !match(dev, /^[A-Za-z0-9_.:-]+$/))
		dev = '';

	let cmds = [];
	if (length(dev)) {
		push(cmds, bin + ' --device ' + dev + ' status --json');
		push(cmds, bin + ' -d ' + dev + ' status --json');
	}
	push(cmds, bin + ' status --json');

	let d = null;
	for (let cmd in cmds) {
		let raw = run(with_timeout(cmd + ' 2>/dev/null'));
		if (!length(trim(raw)))
			continue;
		d = json_object(raw);
		if (type(d) == 'object')
			break;
	}
	if (type(d) != 'object')
		return null;

	let temp = to_num(find_first(d, ['temperature_celsius', 'temperature', 'temp']));
	let rx = to_num(find_first(d, ['rx_power_dbm', 'rx_power', 'rxpower', 'rx_dbm']));
	let tx = to_num(find_first(d, ['tx_power_dbm', 'tx_power', 'txpower', 'tx_dbm']));
	let state = to_str(find_first(d, ['onu_state', 'mpcp_state']));
	let life = to_str(find_first(d, ['lifecycle']));
	if (!length(state)) {
		let sv = to_str(find_first(d, ['state', 'status']));
		if (length(sv) && (match(sv, /^[Oo][1-7]$/) || length(lifecycle_text(sv))))
			state = sv;
	}
	let mode = to_str(find_first(d, ['active_mode', 'configured_mode', 'mode']));
	let serial = to_str(find_first(d, ['serial_number', 'serial', 'sn']));
	let volt = to_num(find_first(d, ['voltage_volts', 'voltage']));
	let bias = to_num(find_first(d, ['tx_bias_ma', 'bias']));
	let onu = to_num(find_first(d, ['onu_id', 'onuid']));
	let optv = find_first(d, ['optical_signal', 'optical_signal_present']);
	let opt = (type(optv) == 'bool') ? optv : null;

	let errv = find_first(d, ['error']);
	if (errv == true || errv == 1 || lc(to_str(errv)) == 'true') {
		temp = null;
		rx = null;
		tx = null;
	}
	if (opt == false) {
		rx = null;
		tx = null;
		state = '';
	}

	return {
		source: 'ponctl',
		device: dev || to_str(find_first(d, ['device', 'dev'])),
		state,
		lifecycle: life,
		mode,
		temp,
		rx,
		tx,
		voltage: volt,
		bias,
		onu_id: onu,
		serial,
		optical_signal: opt
	};
}

function line_dbm(line) {
	let m = match(line, /(-?[0-9]+(\.[0-9]+)?)\s*dbm/);
	if (m)
		return to_num(m[1]);
	m = match(line, /([0-9]+(\.[0-9]+)?)\s*mw/);
	if (m) {
		let mw = to_num(m[1]);
		if (mw != null && mw > 0)
			return 10 * log(mw) / log(10);
	}
	return null;
}

function from_ethtool(iface) {
	if (!length(iface) || !match(iface, /^[A-Za-z0-9_.:-]+$/))
		return null;
	if (!length(trim(run('command -v ethtool 2>/dev/null'))))
		return null;

	let out = run(with_timeout('ethtool -m ' + iface + ' 2>/dev/null'));
	if (!length(out))
		return null;

	let temp = null, rx = null, tx = null;
	for (let line in split(out, '\n')) {
		let low = lc(line);
		if (temp == null && index(low, 'temperature') >= 0) {
			let m = match(low, /(-?[0-9]+(\.[0-9]+)?)\s*degrees c/);
			if (m)
				temp = to_num(m[1]);
		}
		if (rx == null && index(low, 'receiver signal average optical power') >= 0)
			rx = line_dbm(low);
		if (tx == null && index(low, 'laser output power') >= 0)
			tx = line_dbm(low);
	}
	if (temp == null && rx == null && tx == null)
		return null;

	return {
		source: 'ethtool',
		device: iface,
		state: '',
		lifecycle: '',
		mode: '',
		temp,
		rx,
		tx,
		voltage: null,
		bias: null,
		onu_id: null,
		serial: '',
		optical_signal: null
	};
}

function from_hwmon() {
	for (let h in fs.glob('/sys/class/hwmon/hwmon*') ?? []) {
		let name = lc(trim(fs.readfile(h + '/name') ?? ''));
		if (!match(name, /(sfp|optic|pon|xpon)/))
			continue;

		let temp = file_num(h + '/temp1_input');
		if (temp != null)
			temp = temp / 1000.0;
		// 内核 sfp 驱动以微瓦上报光功率：dBm = 10 * log10(µW / 1000)
		let p1 = file_num(h + '/power1_input');
		let p2 = file_num(h + '/power2_input');
		let tx = (p1 != null && p1 > 0) ? (10 * log(p1 / 1000.0) / log(10)) : null;
		let rx = (p2 != null && p2 > 0) ? (10 * log(p2 / 1000.0) / log(10)) : null;

		if (temp != null || rx != null || tx != null) {
			return {
				source: 'hwmon',
				device: name,
				state: '',
				lifecycle: '',
				mode: '',
				temp,
				rx,
				tx,
				voltage: null,
				bias: null,
				onu_id: null,
				serial: '',
				optical_signal: null
			};
		}
	}
	return null;
}

function cache_read(now) {
	let raw = fs.readfile(CACHE_PATH);
	if (!raw)
		return null;
	let obj = null;
	try {
		obj = json(raw);
	} catch (e) {
		return null;
	}
	if (type(obj) != 'object')
		return null;
	let ts = obj.ts;
	if (type(ts) != 'int' && type(ts) != 'double')
		return null;
	if (now - ts < 0 || now - ts > CACHE_TTL)
		return null;
	return (type(obj.data) == 'object') ? obj.data : null;
}

function cache_write(now, data) {
	try {
		fs.writefile(CACHE_PATH, sprintf('%J', { ts: now, data: data }));
	} catch (e) {}
}

export function collect_pon(cfg) {
	let enabled = lc(trim(cfg_str(cfg, 'pon', '1')));
	if (enabled == '0' || enabled == 'off' || enabled == 'false' || enabled == 'disabled')
		return { available: false, source: 'none' };

	let now = time();
	let cached = cache_read(now);
	if (cached != null)
		return cached;

	let res = from_command(trim(cfg_str(cfg, 'pon_command', '')));
	if (res == null)
		res = from_ponctl(cfg);
	if (res == null)
		res = from_ethtool(trim(cfg_str(cfg, 'pon_sfp_iface', '')));
	if (res == null)
		res = from_hwmon();

	let out;
	if (res == null) {
		out = { available: false, source: 'none' };
	} else {
		let text = state_text(to_str(res.state));
		if (!length(text))
			text = lifecycle_text(res.lifecycle);
		out = {
			available: true,
			source: res.source,
			device: res.device ?? '',
			state: res.state ?? '',
			state_text: text,
			lifecycle: res.lifecycle ?? '',
			mode: res.mode ?? '',
			temp: res.temp ?? null,
			rx_dbm: res.rx ?? null,
			tx_dbm: res.tx ?? null,
			voltage: res.voltage ?? null,
			bias: res.bias ?? null,
			optical_signal: (type(res.optical_signal) == 'bool') ? res.optical_signal : null,
			onu_id: res.onu_id ?? null,
			serial: res.serial ?? ''
		};
	}

	cache_write(now, out);
	return out;
}
