#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/arm_info.sh"
die() { echo "TEST FAIL: $*" >&2; exit 1; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
cat >"$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    'list-unit-files sssd.service --no-legend')
        [[ $SERVICE_FIXTURE == absent ]] || echo 'sssd.service enabled' ;;
    'list-unit-files cups.service --no-legend')
        [[ $SERVICE_FIXTURE == absent ]] || echo 'cups.service enabled' ;;
    'is-active sssd'|'is-active cups')
        if [[ $SERVICE_FIXTURE == active ]]; then echo active; else echo failed; exit 3; fi ;;
    'show sssd -p Result --value'|'show cups -p Result --value') echo exit-code ;;
esac
EOF
cat >"$T/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == --system && ${2:-} == -u ]] || exit 0
printf '%s\n' "$*" >> "$SERVICE_CALLS"
case "$SERVICE_FIXTURE:$3" in
    symptoms:sssd.service)
        printf '%s\n' '-- Journal begins at Tue 2026-10-01 09:00:00 UTC. --' \
            '1790848800.111111 arm.internal.example sssd_be[123]: Cannot resolve host ad.internal.example' \
            '1790848801.222222 arm.internal.example sssd_be[234]: Cannot resolve host ad.internal.example' ;;
    symptoms:cups.service)
        echo '1790848801.222222 arm.internal.example cupsd[123]: Unable to connect to printer.internal.example: timed out' ;;
    unreadable:sssd.service) echo 'Permission denied' >&2; exit 1 ;;
    unreadable:cups.service)
        echo 'Hint: You are currently not seeing messages from other users and the system.' >&2
        echo '1790848801.222222 arm.internal.example cupsd[123]: Unable to connect to printer.internal.example: timed out' ;;
    empty:sssd.service)
        printf '%s\n' '-- Logs begin at Tue 2026-10-01 09:00:00 UTC, end at Tue 2026-10-01 10:00:00 UTC. --' '-- No entries --' ;;
    empty:cups.service) exec sleep 10 ;;
    clock:sssd.service)
        echo '1790848801.222222 arm.internal.example sssd_be[123]: Clock skew too great' ;;
esac
EOF
cat >"$T/bin/timedatectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in *NTPSynchronized*) echo no;; esac
EOF
cat >"$T/bin/chronyc" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat >"$T/bin/lpstat" <<'EOF'
#!/usr/bin/env bash
if [[ $SERVICE_FIXTURE == active ]]; then
    echo 'lpstat: No destinations added.' >&2
else
    echo 'lpstat: Scheduler is not running.' >&2
fi
exit 1
EOF
chmod +x "$T/bin"/*
for fixture in symptoms unreadable empty clock active absent; do
    rc=0
    calls="$T/$fixture.calls"
    : > "$calls"
    PATH="$T/bin:$PATH" SERVICE_FIXTURE="$fixture" SERVICE_CALLS="$calls" \
        bash "$SCRIPT" --json --privacy > "$T/$fixture.json" || rc=$?
    ((rc<=3)) || die "$fixture exit $rc"
    if [[ $fixture == active || $fixture == absent ]]; then
        [[ ! -s $calls ]] || die 'active/absent services should not query unit journals'
    else
        expected=$'--system -u sssd.service -b -p 0..4 -n 200 -o short-unix --no-pager\n--system -u cups.service -b -p 0..4 -n 200 -o short-unix --no-pager'
        [[ $(cat "$calls") == "$expected" ]] || die "$fixture should query each service once with the entry limit"
    fi
done

rc=0
PATH="$T/bin:$PATH" SERVICE_FIXTURE=active SERVICE_CALLS="$T/active.calls" \
    bash "$SCRIPT" --privacy > "$T/active.txt" || rc=$?
((rc<=3)) || die "active TXT exit $rc"
grep -Fq 'очередей 0' "$T/active.txt" || die 'active scheduler without printers should show zero queues'

rc=0
PATH="$T/bin:$PATH" SERVICE_FIXTURE=symptoms SERVICE_CALLS="$T/symptoms.calls" \
    bash "$SCRIPT" --privacy > "$T/failed.txt" || rc=$?
((rc<=3)) || die "failed TXT exit $rc"
grep -Fq 'очередей Н/Д' "$T/failed.txt" || die 'unavailable scheduler should show unknown queues'

python3 - "$T" <<'PY' || die services
import json
import sys
from pathlib import Path

fixtures = Path(sys.argv[1])

def load(fixture):
    raw = (fixtures / f'{fixture}.json').read_text(encoding='utf-8')
    for private in ('internal.example', 'Cannot resolve host', 'Permission denied', 'You are currently not seeing', 'Clock skew too great'):
        assert private not in raw, (fixture, private)
    return json.loads(raw)

report = load('symptoms')
assert report['schema_version'] == 1
d = report['diagnostics']
assert d['time_sync'] == 'Нет'
for service in ('sssd', 'cups'):
    assert d[service + '_result'] == 'exit-code'
    assert d[service + '_journal_status'] == 'sampled'
    assert d[service + '_error_count'] == 1
    assert d[service + '_likely_cause'].startswith('Сеть')
assert any('Системное время не синхронизировано' in r['title'] for r in report['recommendations'])
cups = next(r for r in report['recommendations'] if r['title'] == 'Служба CUPS завершилась с ошибкой')
assert d['cups_likely_cause'] in cups['impact']

for fixture, status in (('unreadable', 'unavailable'), ('active', 'not_checked'), ('absent', 'not_checked')):
    d = load(fixture)['diagnostics']
    for service in ('sssd', 'cups'):
        assert d[service + '_journal_status'] == status
        assert d[service + '_error_count'] is None
        if fixture == 'unreadable':
            assert d[service + '_likely_cause'] == 'Журнал сервиса недоступен'

d = load('empty')['diagnostics']
assert d['sssd_journal_status'] == 'sampled' and d['sssd_error_count'] == 0
assert d['sssd_likely_cause'] == 'Причина по доступному журналу не определена'
assert d['cups_journal_status'] == 'unavailable' and d['cups_error_count'] is None

d = load('clock')['diagnostics']
assert d['sssd_error_count'] == 1 and d['sssd_journal_status'] == 'sampled'
assert d['sssd_likely_cause'].startswith('Синхронизация времени/NTP')
PY
echo 'OK: service failure analysis passed'
