#!/usr/bin/env python3
"""netwatch.py: monitors and analysis for .github/install-restart-e2e/run.sh (CI only, standard library only).

Monitors write JSON lines whose "t" is the Unix time (float) and stop when the file given with --stop exists:
  http    a URL (status.php through the gateway), one request every --interval s, --timeout s each
  dns     a DNS query (type A) to a server, from the network namespace the monitor runs in
  neigh   the neighbour (ARP) entries for an address, polled (run inside the app's network namespace)
  bridge  a bridge's MAC address and its ports with theirs, polled (run inside the rootless network namespace)
  occ     `occ status` in the app container: exit code, standard output and standard error kept apart
  spawn   the output lines of a command, each with the Unix time in front (ip monitor, tcpdump)
Analysis:
  analyze <sample dir>     <sample dir>/analysis.json for one sample or one mechanism action
  aggregate <results dir>  samples.json and samples.md over every analysis.json (and the job summary)
"""
import argparse
import glob
import http.client
import json
import os
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.parse


def now():
    return time.time()


class Out:
    def __init__(self, path):
        self.handle = open(path, 'a', buffering=1)

    def write(self, **record):
        record.setdefault('t', now())
        self.handle.write(json.dumps(record, sort_keys=True) + '\n')


def stopped(args):
    return os.path.exists(args.stop)


def pace(next_t, interval):
    next_t += interval
    delay = next_t - now()
    if delay > 0:
        time.sleep(delay)
        return next_t
    return now()


def head(text, lines=8, width=300):
    rows = [line.rstrip()[:width] for line in (text or '').splitlines() if line.strip()]
    return rows[:lines]


# ---- monitors ---------------------------------------------------------------------------------------------------
def cmd_http(args):
    out = Out(args.out)
    url = urllib.parse.urlsplit(args.url)
    next_t = now()
    while not stopped(args):
        started = now()
        record = {'t': started}
        try:
            conn = http.client.HTTPConnection(url.hostname, url.port or 80, timeout=args.timeout)
            conn.request('GET', url.path or '/')
            response = conn.getresponse()
            body = response.read(600)
            conn.close()
            record.update(code=response.status, ok=response.status == 200 and b'"installed":true' in body)
        except TimeoutError:
            record.update(ok=False, err='timeout')
        except ConnectionRefusedError:
            record.update(ok=False, err='refused')
        except http.client.RemoteDisconnected:
            record.update(ok=False, err='disconnected')
        except ConnectionResetError:
            record.update(ok=False, err='reset')
        except (OSError, http.client.HTTPException) as exc:
            record.update(ok=False, err=f'{type(exc).__name__}: {str(exc)[:80]}')
        record['ms'] = round((now() - started) * 1000)
        out.write(**record)
        next_t = pace(next_t, args.interval)


def dns_packet(name, qid):
    header = struct.pack('>HHHHHH', qid, 0x0100, 1, 0, 0, 0)
    labels = b''.join(bytes([len(part)]) + part.encode() for part in name.split('.') if part)
    return header + labels + b'\0' + struct.pack('>HH', 1, 1)


def cmd_dns(args):
    out = Out(args.out)
    qid = 0
    next_t = now()
    while not stopped(args):
        qid = (qid + 1) & 0xFFFF
        started = now()
        record = {'t': started}
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(args.timeout)
        try:
            sock.sendto(dns_packet(args.name, qid), (args.server, 53))
            while True:
                data, _ = sock.recvfrom(4096)
                if len(data) >= 12 and struct.unpack('>H', data[:2])[0] == qid:
                    break
            flags, answers = struct.unpack('>H', data[2:4])[0], struct.unpack('>H', data[6:8])[0]
            record.update(ok=True, rcode=flags & 0xF, answers=answers)
        except TimeoutError:
            record.update(ok=False, err='timeout')
        except OSError as exc:
            record.update(ok=False, err=f'{type(exc).__name__}: {str(exc)[:80]}')
        finally:
            sock.close()
        record['ms'] = round((now() - started) * 1000)
        out.write(**record)
        next_t = pace(next_t, args.interval)


def ip_json(words):
    try:
        proc = subprocess.run(['ip', '-j'] + words, capture_output=True, text=True, timeout=5)
    except subprocess.TimeoutExpired:
        return None
    if proc.returncode != 0:
        return None
    try:
        return json.loads(proc.stdout or '[]')
    except ValueError:
        return None


def cmd_neigh(args):
    out = Out(args.out)
    last = None
    while not stopped(args):
        rows = ip_json(['-4', 'neigh', 'show', args.dst])
        entries = None if rows is None else [
            {'dev': r.get('dev'), 'lladdr': r.get('lladdr'), 'state': '/'.join(r.get('state', []))} for r in rows]
        key = json.dumps(entries, sort_keys=True)
        if key != last:
            out.write(entries=entries)
            last = key
        time.sleep(args.interval)


def cmd_bridge(args):
    out = Out(args.out)
    last = None
    while not stopped(args):
        bridge = ip_json(['link', 'show', 'dev', args.dev])
        ports = ip_json(['link', 'show', 'master', args.dev])
        state = {'mac': bridge[0].get('address') if bridge else None,
                 'ports': sorted([p.get('ifindex'), p.get('ifname'), p.get('address')] for p in (ports or []))}
        key = json.dumps(state, sort_keys=True)
        if key != last:
            out.write(**state)
            last = key
        time.sleep(args.interval)


def cmd_occ(args):
    out = Out(args.out)
    next_t = now()
    while not stopped(args):
        started = now()
        try:
            proc = subprocess.run(['podman', 'exec', '-u', 'www-data', args.container, 'php', '/var/www/html/occ',
                                   'status'], capture_output=True, text=True, timeout=args.timeout)
            record = {'rc': proc.returncode, 'stdout': head(proc.stdout), 'stderr': head(proc.stderr)}
        except subprocess.TimeoutExpired:
            record = {'rc': None, 'err': 'timeout'}
        record.update(t=started, ms=round((now() - started) * 1000))
        out.write(**record)
        next_t = pace(next_t, args.interval)


def cmd_spawn(args):
    out = open(args.out, 'a', buffering=1)
    cmd = args.cmd[1:] if args.cmd and args.cmd[0] == '--' else args.cmd
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
    count = [0]

    def reader():
        for line in proc.stdout:
            if count[0] < args.max_lines:
                out.write(f'{now():.6f} {line.rstrip()}\n')
            count[0] += 1

    thread = threading.Thread(target=reader, daemon=True)
    thread.start()
    while not stopped(args) and proc.poll() is None:
        time.sleep(0.2)
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()
    thread.join(5)
    out.write(f'{now():.6f} # spawn: {count[0]} line(s), exit code {proc.returncode}\n')


# ---- analysis ---------------------------------------------------------------------------------------------------
def load_jsonl(path):
    rows = []
    if os.path.exists(path):
        with open(path, errors='replace') as handle:
            for line in handle:
                try:
                    rows.append(json.loads(line))
                except ValueError:
                    pass
    rows.sort(key=lambda r: r.get('t', 0))
    return rows


def windows(rows, t0, t1, ok=lambda r: bool(r.get('ok'))):
    """Failure windows within [t0, t1]: from the first failing probe to the next good one."""
    found, cur = [], None
    for row in rows:
        t = row.get('t', 0)
        if t < t0 or t > t1:
            continue
        if not ok(row):
            if cur is None:
                cur = {'start': t, 'probes': 0, 'errors': {}}
            cur['probes'] += 1
            err = str(row.get('err') or row.get('code') or row.get('rc'))
            cur['errors'][err] = cur['errors'].get(err, 0) + 1
        elif cur is not None:
            cur['end'] = t
            found.append(cur)
            cur = None
    if cur is not None:
        cur['end'] = t1
        cur['open'] = True
        found.append(cur)
    for w in found:
        w['seconds'] = round(w['end'] - w['start'], 2)
    return found


def summarize(ws):
    return {'max_s': max((w['seconds'] for w in ws), default=0.0),
            'total_s': round(sum(w['seconds'] for w in ws), 2), 'windows': len(ws)}


def read_ifmap(path):
    names = {}
    if os.path.exists(path):
        for line in open(path):
            parts = line.split()
            if len(parts) >= 2 and parts[0].isdigit():
                names[int(parts[0])] = parts[1]
    return names


def mac_changes(rows, ifmap):
    changes, prev = [], None
    for row in rows:
        if prev is not None and row.get('mac') and prev.get('mac') and row['mac'] != prev['mac']:
            before = {p[2]: p[0] for p in prev.get('ports', [])}
            after = {p[2] for p in row.get('ports', [])}
            owner_ifindex = before.get(prev['mac'])
            changes.append({
                't': row['t'], 'old': prev['mac'], 'new': row['mac'],
                'old_owner': ifmap.get(owner_ifindex, f'ifindex {owner_ifindex}') if owner_ifindex else 'no port',
                'old_still_local': prev['mac'] in after,
                'ports_before': len(prev.get('ports', [])), 'ports_after': len(row.get('ports', []))})
        if row.get('mac'):
            prev = row
    return changes


def neigh_changes(rows):
    out, last = [], None
    for row in rows:
        entries = row.get('entries') or []
        lladdr = entries[0].get('lladdr') if entries else None
        state = entries[0].get('state') if entries else 'none'
        key = (lladdr, state)
        if key != last:
            out.append({'t': row['t'], 'lladdr': lladdr, 'state': state})
            last = key
    return out


def cached_mac_gone(bridge, mac, until, ifmap):
    """When the app's cached gateway MAC stopped being the bridge's own address, and whose port had it. The bridge
    takes frames to its own address only: a port that still has the old address does not help (2 of the 6 changes
    in run 52176430902 kept it on a port and stalled as long), so a port is not counted as reachable."""
    gone_t, owner, was_own = None, None, False
    for row in bridge:
        if row.get('t', 0) > until:
            break
        ports = {p[2]: p[0] for p in row.get('ports', [])}
        if mac in ports:
            owner = ifmap.get(ports[mac], f'ifindex {ports[mac]}')
        own = mac == row.get('mac')
        if was_own and not own:
            gone_t = row['t']
        was_own = own
    return gone_t, owner


def lowest_port_moves(rows):
    """Each change of the lowest MAC address among the bridge's ports (rows without ports skipped). The kernel gives
    a bridge whose address nobody set (netavark < 1.9, not pinned) the lowest address among its ports, so every
    change here would have moved such a bridge - whether this one moved depends on its pin."""
    moves, last = [], None
    for row in rows:
        macs = [p[2] for p in row.get('ports', []) if len(p) > 2 and p[2]]
        if not macs:
            continue
        low = min(macs)
        if last is not None and low != last:
            moves.append({'t': row['t'], 'old': last, 'new': low})
        last = low
    return moves


def model_outage(changes, neigh):
    """The corrected model: a bridge MAC change strands the app while its neighbour entry for the bridge address
    still holds the old address (whoever's port has it), until that entry is resolved again. Returns whether the
    model expects an outage and the times of the changes that strand the app; None without neighbour data."""
    if not neigh:
        return None, []
    hits = [round(c['t'], 2) for c in changes if lladdr_at(neigh, c['t'] - 0.001) == c['old']]
    return bool(hits), hits


def first_ok(rows, t0, t1, ok=lambda r: bool(r.get('ok'))):
    """The time of the first good probe within [t0, t1], or None."""
    for row in rows:
        if t0 <= row.get('t', 0) <= t1 and ok(row):
            return row['t']
    return None


def joins(bridge, ifmap):
    """When each container of the final port map first appears as a port of the bridge, in order."""
    seen = {}
    for row in bridge:
        for port in row.get('ports', []):
            if port and port[0] in ifmap and ifmap[port[0]] not in seen:
                seen[ifmap[port[0]]] = row['t']
    return sorted(seen.items(), key=lambda item: item[1])


def lladdr_at(changes, t):
    value = None
    for change in changes:
        if change['t'] <= t:
            value = change['lladdr']
        else:
            break
    return value


def cmd_analyze(args):
    d = args.dir
    with open(os.path.join(d, 'markers.json')) as handle:
        m = json.load(handle)
    t0 = m.get('t_step_start') or m.get('t_monitor_start')
    t1 = m.get('t_monitor_end') or now()
    ifmap_after = read_ifmap(os.path.join(d, 'ifmap-after.txt'))
    ifmap = read_ifmap(os.path.join(d, 'ifmap-before.txt'))
    ifmap.update(ifmap_after)
    status = load_jsonl(os.path.join(d, 'status.jsonl'))
    st_w = windows(status, t0, t1)
    stall_w = [w for w in st_w if any(k in ('timeout', '500', '502', '503', '504') for k in w['errors'])]
    dns_app = load_jsonl(os.path.join(d, 'dns-app.jsonl'))
    dns_app_w = windows(dns_app, t0, t1)
    dns_ns_w = windows(load_jsonl(os.path.join(d, 'dns-ns.jsonl')), t0, t1)
    occ_rows = load_jsonl(os.path.join(d, 'occ.jsonl'))
    occ_ok = lambda r: r.get('rc') == 0  # noqa: E731
    occ_w = windows(occ_rows, t0, t1, ok=occ_ok)
    occ_fail = [r for r in occ_rows if t0 <= r.get('t', 0) <= t1 and r.get('rc') != 0]
    bridge = load_jsonl(os.path.join(d, 'bridge.jsonl'))
    changes = mac_changes(bridge, ifmap)
    neigh_rows = load_jsonl(os.path.join(d, 'neigh-app.jsonl'))
    neigh = neigh_changes(neigh_rows)
    moves = lowest_port_moves(bridge)
    model_expects, model_hits = model_outage(changes, neigh)
    # After a start of the whole stack (a fresh install, a full start) the first probes fail until it is up: what
    # counts there is an outage after the first good answer.
    up = {}
    for key, rows, ok in (('status', status, lambda r: bool(r.get('ok'))), ('dns_app', dns_app, lambda r: bool(r.get('ok'))),
                          ('occ', occ_rows, occ_ok)):
        t_ok = first_ok(rows, t0, t1, ok)
        up[key] = {'first_ok_s': round(t_ok - t0, 2) if t_ok else None,
                   **summarize(windows(rows, t_ok, t1, ok) if t_ok else [])}
    joined = joins(bridge, ifmap_after)
    app_join_t = dict(joined).get('nextcloud-app')
    correlation = []
    for w in dns_app_w:
        if w['seconds'] < 2:
            continue
        cached = lladdr_at(neigh, w['start'] + 0.5)
        item = {'outage_start': round(w['start'], 2), 'outage_s': w['seconds'], 'app_cached_mac': cached}
        if cached:
            gone_t, owner = cached_mac_gone(bridge, cached, w['start'] + 5, ifmap)
            item.update(cached_mac_port_of=owner, cached_mac_gone_t=round(gone_t, 2) if gone_t else None,
                        outage_start_minus_gone_s=round(w['start'] - gone_t, 2) if gone_t else None)
            later = [n for n in neigh if n['t'] >= w['start'] and n['lladdr'] and n['lladdr'] != cached]
            if later:
                item.update(app_neigh_new_mac=later[0]['lladdr'], app_neigh_new_mac_t=round(later[0]['t'], 2),
                            outage_end_minus_neigh_update_s=round(w['end'] - later[0]['t'], 2))
        prior = [c for c in changes if c['t'] <= w['start'] + 5]
        if prior:
            item['last_mac_change_before'] = {k: prior[-1][k] for k in ('old', 'new', 'old_owner', 'old_still_local')}
            item['last_mac_change_before']['t'] = round(prior[-1]['t'], 2)
        correlation.append(item)
    restarted = m.get('restarted', '')
    result = {
        'label': m.get('label'), 'kind': m.get('kind'), 'tree': m.get('tree'), 'action': m.get('action'),
        'install_rc': m.get('rc'), 'step_seconds': round((m.get('t_step_end') or t0) - t0, 1),
        'silent_failure': bool(m.get('rc')) and not m.get('error_line'),
        'error_line': m.get('error_line', ''), 'restarted': restarted,
        'app_restarted': m.get('app_id_before') != m.get('app_id_after'),
        'bridge_assign_type_before': m.get('assign_before'), 'bridge_assign_type_after': m.get('assign_after'),
        'bridge_mac_before': m.get('mac_before'), 'bridge_mac_after': m.get('mac_after'),
        'mac_changes': changes,
        # the mechanism phase's guess before a restart (does the port with the app's cached address leave?); wrong
        # in 2 of 12 actions of run 52176430902: a lower address joining strands the app too
        'expect_outage_owner_heuristic': m.get('expect_outage'),
        # the corrected model, applied to what happened: a change while the app caches the old address
        'model_outage_expected': model_expects, 'model_outage_change_times': model_hits,
        'outage_measured': (bool(dns_app_w) and max(w['seconds'] for w in dns_app_w) >= 2) if dns_app else None,
        # each change of the lowest port address: a bridge left to the kernel would have moved
        'would_move_unpinned': len(moves), 'lowest_port_moves': moves[:20],
        'joins_s': [[name, round(t - t0, 2)] for name, t in joined],
        # after the app's own join: a change at its join (its port came in lower) cannot strand it
        'mac_changes_after_app_join': [c for c in changes if app_join_t and c['t'] > app_join_t],
        'app_neigh_lladdr_before': m.get('cached_before'), 'cached_owner_before': m.get('cached_owner'),
        'status': summarize(st_w), 'status_stall': summarize(stall_w), 'status_windows': st_w[:20],
        'dns_app': summarize(dns_app_w), 'dns_app_windows': dns_app_w[:20],
        'dns_rootless_netns': summarize(dns_ns_w), 'occ': summarize(occ_w), 'occ_failures': len(occ_fail),
        'occ_failure_example': ({'rc': occ_fail[0].get('rc'), 'stdout': occ_fail[0].get('stdout', [])[:4],
                                 'stderr': occ_fail[0].get('stderr', [])[:4]} if occ_fail else None),
        'after_up': up,
        'app_neigh_changes': neigh[:60], 'correlation': correlation,
        'probes': {'status': len(status), 'bridge_rows': len(bridge), 'dns_app': len(dns_app),
                   'neigh_rows': len(neigh_rows), 'occ': len(occ_rows)},
    }
    with open(os.path.join(d, 'analysis.json'), 'w') as handle:
        json.dump(result, handle, indent=1)
    print(one_line(result))


def one_line(r):
    mc = len(r['mac_changes'])
    return (f"{r['label']}: rc {r['install_rc']}{' SILENT' if r['silent_failure'] else ''}, restarted [{r['restarted']}]"
            f", bridge MAC changes {mc} (an unpinned bridge would have moved {r['would_move_unpinned']} time(s))"
            f", status.php down max {r['status']['max_s']} s"
            f" (stall {r['status_stall']['max_s']} s), app DNS outage max {r['dns_app']['max_s']} s"
            f" (rootless netns {r['dns_rootless_netns']['max_s']} s), occ status failures {r['occ_failures']}"
            f", outage expected by the model: {r['model_outage_expected']}, measured: {r['outage_measured']}")


def cmd_aggregate(args):
    rows = []
    for path in sorted(glob.glob(os.path.join(args.dir, '**', 'analysis.json'), recursive=True)):
        with open(path) as handle:
            rows.append(json.load(handle))
    lines = ['| sample | rc | silent | restarted | bridge MAC changes | unpinned would move | status.php down max /'
             ' total s | stall max s | app DNS outage max s | rootless-netns DNS outage max s | occ status failures'
             ' | step s |',
             '|---|---|---|---|---|---|---|---|---|---|---|---|']
    for r in rows:
        lines.append(f"| {r['label']} | {r['install_rc']} | {'yes' if r['silent_failure'] else 'no'} | {r['restarted']}"
                     f" | {len(r['mac_changes'])} | {r.get('would_move_unpinned', '-')}"
                     f" | {r['status']['max_s']} / {r['status']['total_s']}"
                     f" | {r['status_stall']['max_s']} | {r['dns_app']['max_s']} | {r['dns_rootless_netns']['max_s']}"
                     f" | {r['occ_failures']} | {r['step_seconds']} |")
    with open(os.path.join(args.dir, 'samples.json'), 'w') as handle:
        json.dump(rows, handle, indent=1)
    with open(os.path.join(args.dir, 'samples.md'), 'w') as handle:
        handle.write('\n'.join(lines) + '\n')
    print('\n'.join(lines))
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a') as handle:
            handle.write('\n'.join(lines) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='cmd', required=True)

    def monitor(name, func, interval):
        p = sub.add_parser(name)
        p.add_argument('--out', required=True)
        p.add_argument('--stop', required=True)
        p.add_argument('--interval', type=float, default=interval)
        p.set_defaults(func=func)
        return p

    p = monitor('http', cmd_http, 0.25)
    p.add_argument('--url', required=True)
    p.add_argument('--timeout', type=float, default=2.0)
    p = monitor('dns', cmd_dns, 0.5)
    p.add_argument('--server', required=True)
    p.add_argument('--name', required=True)
    p.add_argument('--timeout', type=float, default=1.0)
    p = monitor('neigh', cmd_neigh, 0.2)
    p.add_argument('--dst', required=True)
    p = monitor('bridge', cmd_bridge, 0.2)
    p.add_argument('--dev', required=True)
    p = monitor('occ', cmd_occ, 3.0)
    p.add_argument('--container', default='nextcloud-app')
    p.add_argument('--timeout', type=float, default=120.0)
    p = monitor('spawn', cmd_spawn, 0.2)
    p.add_argument('--max-lines', type=int, default=20000)
    p.add_argument('cmd', nargs=argparse.REMAINDER)
    p = sub.add_parser('analyze')
    p.add_argument('dir')
    p.set_defaults(func=cmd_analyze)
    p = sub.add_parser('aggregate')
    p.add_argument('dir')
    p.set_defaults(func=cmd_aggregate)
    args = parser.parse_args()
    args.func(args)


if __name__ == '__main__':
    sys.exit(main())
