import * as fs from 'fs';
import * as digest from 'digest';

const board = 'glinet,gl-mt6000';
const release = '25.12.6';

function fail(message) {
	warn('flint2: ', message, '\n');
	exit(2);
}

function read_text(path) {
	let text = fs.readfile(path);
	if (text == null)
		fail('Cannot read ' + path);
	return text;
}

function valid_path(path) {
	return type(path) == 'string' && length(path) > 1 &&
		substr(path, 0, 1) == '/' && substr(path, 1, 1) != '-' && index(path, chr(0)) < 0 &&
		!match(path, /[[:cntrl:]]|\/($|\/|\.{1,2}(\/|$))/);
}

function excluded(path) {
	return index(path, '/etc/smartdns/cache/') == 0 ||
		path == '/etc/apk/world' || path == '/etc/apk/keys/awg-openwrt-feed.pem' ||
		path == '/etc/apk/repositories.d/awg.list';
}

function include_directory(dirs, path) {
	if (path == '/' || exists(dirs, path))
		return;
	include_directory(dirs, fs.dirname(path));
	let info = fs.lstat(path);
	if (!info || info.type != 'directory')
		fail('Expected a real directory at ' + path);
	dirs[path] = info;
}

// tar -T copies the leaves. Restoring explicit directory metadata also
// preserves the private profile directories and the SmartDNS cache owner.
function prepare(list, tree) {
	let dirs = {}, leaves = {};
	let contents = fs.lsdir(tree);
	if (fs.lstat(tree)?.type != 'directory' || contents == null || length(contents))
		fail('The capture staging directory must be empty');
	include_directory(dirs, '/etc/uci-defaults');
	if (fs.lstat('/etc/smartdns/cache'))
		include_directory(dirs, '/etc/smartdns/cache');

	for (let path in split(read_text(list), '\n')) {
		if (!length(path))
			continue;
		if (!valid_path(path))
			fail('Invalid path in the sysupgrade file list');
		if (excluded(path))
			continue;
		include_directory(dirs, fs.dirname(path));
		let info = fs.lstat(path);
		if (!info || (info.type != 'file' && info.type != 'link'))
			fail('Expected a regular file or symlink at ' + path);
		leaves[path] = true;
	}
	for (let path in sort(keys(dirs))) {
		let dst = tree + path, info = dirs[path];
		if (!fs.mkdir(dst, 0700) || !fs.chown(dst, info.uid, info.gid) ||
		    !fs.chmod(dst, info.mode))
			fail('Cannot preserve directory metadata for ' + path);
	}
	for (let path in sort(keys(leaves)))
		print(substr(path, 1), '\n');
}

function describe_directory(tree, parent, entries) {
	let names = fs.lsdir(tree + parent);
	if (names == null)
		fail('Cannot enumerate capture directory ' + parent);
	for (let name in sort(names)) {
		let path = parent + '/' + name, src = tree + path, info = fs.lstat(src);
		if (!valid_path(path) || excluded(path) || !info)
			fail('Invalid entry in capture tree');
		let row = { type: info.type, mode: info.mode, uid: info.uid, gid: info.gid };
		entries[path] = row;
		if (info.type == 'directory') {
			describe_directory(tree, path, entries);
		} else if (info.type == 'file') {
			row.size = info.size;
			row.sha256 = digest.sha256_file(src);
			if (!row.sha256)
				fail('Cannot hash ' + path);
		} else if (info.type == 'link') {
			row.target = fs.readlink(src);
			if (!row.target)
				fail('Cannot read symlink ' + path);
		} else {
			fail('Unsupported file type at ' + path);
		}
	}
}

function unsigned(value, max) {
	return type(value) == 'int' && value >= 0 && value <= max;
}

function read_entries(file) {
	let manifest;
	try { manifest = json(read_text(file)); }
	catch (e) { fail('Invalid state JSON'); }
	if (manifest?.format !== 1 || manifest.board !== board || manifest.release !== release ||
	    type(manifest.entries) != 'object' || !length(manifest.entries))
		fail('Unsupported state manifest');
	let entries = manifest.entries;
	for (let path, row in entries) {
		if (!valid_path(path) || excluded(path))
			fail('Invalid path in state manifest');
		let parent = fs.dirname(path);
		if (parent != '/' && entries[parent]?.type != 'directory')
			fail('Missing parent directory entry for ' + path);
		if (type(row) != 'object' || !unsigned(row.mode, 07777) ||
		    !unsigned(row.uid, 4294967294) || !unsigned(row.gid, 4294967294))
			fail('Invalid file metadata for ' + path);
		switch (row.type) {
		case 'directory':
			break;
		case 'link':
			if (type(row.target) != 'string' || !length(row.target) ||
			    index(row.target, chr(0)) >= 0)
				fail('Invalid symlink target for ' + path);
			break;
		case 'file':
			if (type(row.size) != 'int' || row.size < 0 ||
			    type(row.sha256) != 'string' || !match(row.sha256, /^[0-9a-f]{64}$/))
				fail('Invalid file digest or size for ' + path);
			break;
		default:
			fail('Unsupported file type for ' + path);
		}
	}
	return entries;
}

// OpenWrt preinit restores these files, then appends local accounts absent
// from the backup. The captured bytes must still occur unchanged at the start.
function account_file_matches(path, row) {
	let text = read_text(path), prefix = substr(text, 0, row.size);
	if (digest.sha256(prefix) != row.sha256 || substr(prefix, -1) != '\n')
		return false;
	let names = {};
	for (let line in split(prefix, '\n'))
		names[split(line, ':')[0]] = true;
	let suffix = substr(text, row.size);
	if (substr(suffix, -1) != '\n')
		return false;
	let lines = split(suffix, '\n');
	pop(lines);
	for (let line in lines) {
		let end = index(line, ':'), name = substr(line, 0, end);
		if (end < 1 || exists(names, name))
			return false;
		names[name] = true;
	}
	return true;
}

function same_file(path, row, info) {
	if (info.size == row.size) {
		let hash = digest.sha256_file(path);
		if (!hash)
			fail('Cannot hash ' + path);
		return hash == row.sha256;
	}
	return info.size > row.size && (path == '/etc/passwd' || path == '/etc/group' ||
		path == '/etc/shadow') && account_file_matches(path, row);
}

function check(file) {
	let entries = read_entries(file), changed = false;
	// Lexical order visits each directory before its descendants. Never
	// inspect a child through a conflicting symlink in the target filesystem.
	for (let path in sort(keys(entries))) {
		let row = entries[path], info = fs.lstat(path);
		if (!info && fs.error() != 'No such file or directory')
			fail('Cannot inspect ' + path);
		if (info && info.type != row.type)
			fail('Conflicting file type at ' + path);
		if (!info || info.mode != row.mode || info.uid != row.uid || info.gid != row.gid ||
		    (row.type == 'file' && !same_file(path, row, info)) ||
		    (row.type == 'link' && fs.readlink(path) != row.target)) {
			printf('Changed %s\n', path);
			changed = true;
		}
	}
	return changed ? 1 : 0;
}

switch (ARGV[0]) {
case 'prepare':
	if (length(ARGV) != 3) fail('prepare needs a list and a staging directory');
	prepare(ARGV[1], ARGV[2]);
	break;
case 'describe':
	if (length(ARGV) != 2) fail('describe needs a staging directory');
	let entries = {};
	describe_directory(ARGV[1], '', entries);
	printf('%J\n', { format: 1, board, release, entries });
	break;
case 'check':
	if (length(ARGV) != 2) fail('check needs a state manifest');
	exit(check(ARGV[1]));
default:
	fail('Expected prepare, describe or check');
}
