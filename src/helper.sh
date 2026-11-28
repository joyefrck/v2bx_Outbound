#!/usr/bin/env bash
# V2bX SOCKS Helper 2.8 - Bash + jq + curl. No Python runtime required.
set -uo pipefail

VERSION=2.8.2
HEALTH_ERROR=''
TASK_DIR='' TX_DIR='' ATOMIC_TMP=''
TX_ARMED=false
CONFIG_PATH='' WORK_DIR='' BACKUP_ROOT=''
FILES=()
SELF_PATH='' RELOAD_HELPER=false
V2BX_BINARY=/usr/local/V2bX/V2bX
JOB_DIR='' BACKGROUND_SUBMITTED=false

ui_paint() {
    local tone=$1
    # Muted blue-grey body text, without bold white prompts.
    case $tone in 37|'1;37')
        if [[ ${TERM:-} == *256color* || ${COLORTERM:-} == truecolor || ${COLORTERM:-} == 24bit ]]; then
            tone='38;5;109'
        else tone=36; fi;;
    esac
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[%sm%s\033[0m' "$tone" "$2"
    else printf '%s' "$2"; fi
}
ui_line() { ui_paint "$1" "$2"; printf '\n'; }
ui_section() { printf '\n'; ui_line '1;36' "  ── $1 ──"; }
ui_option() { ui_paint '1;36' "  $1. "; ui_line 37 "$2"; }
say() { ui_line 37 "$*"; }
fail() { ui_line '1;31' "未完成：$*" >&2; return 1; }
ask() {
    local prompt=$1 default=${2:-}
    ui_paint '1;36' '  › ' >&9
    ui_paint '1;37' "$prompt" >&9
    [[ -z $default ]] || ui_paint 36 " [$default]" >&9
    ui_paint '1;37' '：' >&9
    IFS= read -r REPLY <&9 || return 1
    [[ -n $REPLY ]] || REPLY=$default
}
confirm() { ask "$1（输入 y 确认，回车取消）" && [[ $REPLY == y || $REPLY == Y ]]; }
secret_read() { ask "$1"; }
show_menu() {
    printf '\n'
    ui_line '1;36' '  +--------------------------------------+'
    ui_line '1;36' '  |   >_  V2bX  /  SOCKS STATION         |'
    ui_line '1;36' '  +--------------------------------------+'
    say "  为节点挑一个出口    v${VERSION}"
    ui_section '◇ 出口与连接'
    ui_option 1 '配置 / 更换一个节点的 SOCKS 出口'
    ui_option 2 '只测试 SOCKS（不改配置）'
    ui_option 3 '查看 SOCKS 出口配置'
    ui_section '↻ 状态与维护'
    ui_option 4 '查看节点与服务状态'
    ui_option 5 '恢复修改前的配置'
    ui_option 6 '检查 / 更新助手'
    ui_option 7 '删除一个节点的 SOCKS 出口（恢复默认路由）'
    printf '\n'; ui_option 8 '退出 · 下次见'
}

hash_file() {
    if [[ ! -f $1 || -L $1 ]]; then return 1; fi
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$1" | cut -d ' ' -f 1
    else
        shasum -a 256 -- "$1" | cut -d ' ' -f 1
    fi
}
hash_text() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | cut -c1-12
}
metadata() { stat -c '%a %u %g' "$1" 2>/dev/null || stat -f '%Lp %u %g' "$1"; }
safe_path() { [[ $1 == /* && $1 != *'/../'* && $1 != */.. && $1 =~ ^/[A-Za-z0-9_./+-]+$ && ! -L $1 && -f $1 ]]; }
safe_target() { [[ $1 == /* && $1 != *'/../'* && $1 != */.. && $1 =~ ^/[A-Za-z0-9_./+-]+$ && ! -L $1 && ( ! -e $1 || -f $1 ) && -d ${1%/*} ]]; }
valid_json() { jq -e -s 'length == 1' "$1" >/dev/null 2>&1; }
flush_file() {
    # GNU sync accepts a file; other platforms are used only for development tests.
    if [[ $(uname -s) == Linux ]]; then sync -f "$1"; fi
}
atomic_copy() {
    local src=$1 dest=$2 mode=${3:-600} owner=${4:-}
    [[ ! -L $dest && -d ${dest%/*} ]] || return 1
    ATOMIC_TMP=$(mktemp "${dest%/*}/.v2bx-socks.XXXXXX") || return 1
    if ! cp "$src" "$ATOMIC_TMP" || ! chmod "$mode" "$ATOMIC_TMP"; then
        rm -f "$ATOMIC_TMP"; ATOMIC_TMP=''; return 1
    fi
    if [[ -n $owner ]] && ! chown "$owner" "$ATOMIC_TMP"; then
        rm -f "$ATOMIC_TMP"; ATOMIC_TMP=''; return 1
    fi
    flush_file "$ATOMIC_TMP" || return 1
    mv -f "$ATOMIC_TMP" "$dest" || return 1
    ATOMIC_TMP=''
    flush_file "${dest%/*}"
}

service_state() {
    # RHEL/CentOS 7 returns ENXIO when a requested property (e.g. NRestarts)
    # does not exist. Read available properties, then keep only our fields.
    # pipefail preserves real systemctl failures; leave diagnostics visible.
    systemctl show V2bX.service |
        awk '/^(LoadState|ActiveState|SubState|MainPID|NRestarts|ExecMainStartTimestampMonotonic|ExecStart|WorkingDirectory)=/'
}
property() { sed -n "s/^$1=//p"; }
discover() {
    local state cmd arg path=/etc/V2bX/config.json i=2
    local args=()
    state=$(service_state) || { fail '无法读取 systemd 服务。'; return 1; }
    [[ $(printf '%s\n' "$state" | property LoadState) == loaded ]] || { fail '请先用原脚本安装并配置 V2bX。'; return 1; }
    cmd=$(printf '%s\n' "$state" | property ExecStart)
    [[ $cmd == *'argv[]='* ]] || { fail '服务启动命令不受支持。'; return 1; }
    cmd=${cmd#*argv\[\]=}; cmd=${cmd%% ;*}
    read -r -a args <<< "$cmd"
    [[ ${#args[@]} -ge 2 && ${args[0]##*/} == V2bX && ${args[1]} == server ]] || { fail '服务未使用标准 V2bX 启动方式。'; return 1; }
    V2BX_BINARY=${args[0]}
    while (( i < ${#args[@]} )); do
        arg=${args[$i]}
        case $arg in
            -c|--config) i=$((i+1)); (( i < ${#args[@]} )) || return 1; path=${args[$i]} ;;
            --config=*) path=${arg#*=} ;;
            -w|--watch|--watch=true|--watch=false) ;;
            *) fail '服务含非标准启动参数，助手不自动修改。'; return 1 ;;
        esac
        i=$((i+1))
    done
    WORK_DIR=$(printf '%s\n' "$state" | property WorkingDirectory)
    [[ -n $WORK_DIR ]] || WORK_DIR=/
    [[ $path == /* ]] || path="$WORK_DIR/$path"
    safe_path "$path" && valid_json "$path" || { fail '主配置不是普通标准 JSON 文件，或路径含特殊字符。'; return 1; }
    CONFIG_PATH=$path
    BACKUP_ROOT=${CONFIG_PATH%/*}/socks-helper-backups
}
diagnosis() {
    [[ -z $HEALTH_ERROR ]] || say "健康检查未通过：$HEALTH_ERROR"
    if journalctl -u V2bX.service -n 60 --no-pager -o cat 2>/dev/null | grep -F 'Server does not exist' >/dev/null; then
        say '面板返回 Server does not exist：请检查节点 ID、协议和面板通信密钥。'
    else
        say '请运行 v2bx status / v2bx log 检查服务及面板节点信息。'
    fi
}
node_material_ready() {
    local requirements network path
    requirements=$(jq -r '
      [.Nodes[]?] as $nodes |
      (if ($nodes|length)>0 and all($nodes[]; ((.NodeType // "")|ascii_downcase)=="hysteria2")
       then "udp" else "any" end),
      ($nodes[] | .CertConfig // {} |
       select(.CertMode=="http" or .CertMode=="dns" or .CertMode=="self" or .CertMode=="file") |
       ((.CertFile // ""), (.KeyFile // "")) |
       if type=="string" and length>0 and (test("[\\r\\n]")|not) then . else error("invalid certificate path") end)
    ' "$CONFIG_PATH" 2>/dev/null) || { HEALTH_ERROR='无法读取节点就绪条件。'; return 1; }
    {
        IFS= read -r network
        while IFS= read -r path; do
            [[ -n $path ]] || { HEALTH_ERROR='节点证书或私钥路径未设置。'; return 1; }
            [[ $path == /* ]] || path="$WORK_DIR/$path"
            [[ -s $path ]] || { HEALTH_ERROR='节点证书或私钥尚未就绪，正在等待证书申请完成。'; return 1; }
        done
    } <<< "$requirements"
    # ACME temporarily opens TCP 80 before HY2 opens its real UDP listener.
    if [[ $network == udp ]] && ! grep -Eq "^udp[[:space:]].*pid=$1," <<< "$2"; then
        HEALTH_ERROR='HY2 节点的 UDP 监听尚未就绪。'; return 1
    fi
}
healthy() {
    local seconds=${1:-5} state pid identity='' current i listeners
    HEALTH_ERROR=''
    for ((i=0; i<=seconds; i++)); do
        state=$(service_state) || { HEALTH_ERROR='无法读取 systemd 服务状态。'; return 1; }
        [[ $(printf '%s\n' "$state" | property ActiveState) == active && $(printf '%s\n' "$state" | property SubState) == running ]] || {
            HEALTH_ERROR='服务未处于 active/running 状态。'; return 1;
        }
        pid=$(printf '%s\n' "$state" | property MainPID)
        [[ $pid =~ ^[1-9][0-9]*$ ]] || { HEALTH_ERROR='服务没有有效的主进程 PID。'; return 1; }
        current="$pid:$(printf '%s\n' "$state" | property NRestarts):$(printf '%s\n' "$state" | property ExecMainStartTimestampMonotonic)"
        [[ -z $identity || $identity == "$current" ]] || { HEALTH_ERROR='观察期间服务发生重启或主进程变化。'; return 1; }
        identity=$current
        # Read ss completely before matching: grep -q in a pipe may close early,
        # causing ss to fail with SIGPIPE under pipefail on busy/multi-node hosts.
        listeners=$(ss -H -lntup 2>/dev/null) || { HEALTH_ERROR='无法读取监听端口（ss 执行失败）。'; return 1; }
        grep -Eq "pid=$pid," <<< "$listeners" || { HEALTH_ERROR="没有找到 V2bX 主进程（PID ${pid}）的 TCP/UDP 监听端口。"; return 1; }
        node_material_ready "$pid" "$listeners" || return 1
        (( i == seconds )) || sleep 1
    done
}
service_stop() { systemctl stop V2bX.service >/dev/null 2>&1; }
wait_service_ready() {
    local observe=${1:-5} budget=${2:-30} initial state i pid identity='' current deadline
    # First-time ACME issuance can exceed the normal startup window.
    if jq -e 'any(.Nodes[]?; .CertConfig.CertMode=="http" or .CertConfig.CertMode=="dns")' "$CONFIG_PATH" >/dev/null 2>&1; then
        budget=180
    fi
    deadline=$((SECONDS+budget))
    initial=$(service_state | property NRestarts) || return 1
    for ((i=0; i<budget && SECONDS<deadline; i++)); do
        state=$(service_state) || return 1
        [[ $(printf '%s\n' "$state" | property NRestarts) == "$initial" &&
           $(printf '%s\n' "$state" | property SubState) != auto-restart &&
           $(printf '%s\n' "$state" | property ActiveState) != failed ]] || {
            HEALTH_ERROR='等待节点就绪期间服务失败或发生重启。'; return 1;
        }
        pid=$(printf '%s\n' "$state" | property MainPID)
        if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
            current="$pid:$(printf '%s\n' "$state" | property ExecMainStartTimestampMonotonic)"
            [[ -z $identity || $identity == "$current" ]] || { HEALTH_ERROR='等待节点就绪期间主进程发生变化。'; return 1; }
            identity=$current
        elif [[ -n $identity ]]; then
            HEALTH_ERROR='等待节点就绪期间主进程退出。'; return 1
        fi
        # Listener handoffs in the same process can interrupt observation.
        # Retry readiness, but keep enforcing restart/PID checks and the deadline.
        if healthy 0 && healthy "$observe"; then
            state=$(service_state) || return 1
            current="$(printf '%s\n' "$state" | property MainPID):$(printf '%s\n' "$state" | property ExecMainStartTimestampMonotonic)"
            [[ ( -z $identity || $identity == "$current" ) &&
               $(printf '%s\n' "$state" | property NRestarts) == "$initial" &&
               $(printf '%s\n' "$state" | property ActiveState) == active &&
               $(printf '%s\n' "$state" | property SubState) == running ]] || {
                HEALTH_ERROR='节点观察前后服务状态或主进程发生变化。'; return 1;
            }
            return 0
        fi
        sleep 1
    done
    return 1
}
service_start_check() {
    systemctl start V2bX.service >/dev/null 2>&1 || return 1
    wait_service_ready 15 35
}

validate_endpoint() {
    jq -e '
      (.host|type=="string") and (.host|length>0 and length<=253) and
      (.host|test("^[A-Za-z0-9][A-Za-z0-9.-]*$|^[0-9a-fA-F:]+$")) and
      (.port|type=="number") and (.port>=1 and .port<=65535 and .port==(.port|floor)) and
      (.username|type=="string") and (.password|type=="string") and
      ((.username=="") == (.password=="")) and
      ([.username,.password]|all(.[]; utf8bytelength<=255 and (test("[\\x00-\\x1f\\x7f]")|not))) and
      (.udp|type=="boolean")
    ' "$1" >/dev/null 2>&1
}
probe_socks() {
    local endpoint=$1 url=${2:-https://api.ipify.org} result
    validate_endpoint "$endpoint" || { fail 'SOCKS 地址、端口或账号格式不正确。'; return 1; }
    # URL-encode credentials, then quote the whole URL for curl config syntax.
    # Neither password nor proxy URL is placed in process arguments.
    if ! jq -r '
      "proxy = " + ("socks5h://" +
      (if .username=="" then "" else (.username|@uri)+":"+(.password|@uri)+"@" end) +
      (if (.host|contains(":")) then "["+.host+"]" else .host end) + ":"+(.port|tostring)|@json)
    ' "$endpoint" | curl -q --config - --noproxy '' --silent --show-error --fail \
        --connect-timeout 8 --max-time 15 --max-filesize 256 --url "$url" \
        > "$TASK_DIR/exit-ip" 2> "$TASK_DIR/curl-error"; then
        fail 'SOCKS 测试未通过，请检查地址、账号、IP 白名单和网络。'; return 1
    fi
    result=$(cat "$TASK_DIR/exit-ip")
    if ! printf '%s' "$result" | jq -Re '
      (test("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$") and (split(".")|all(.[]; tonumber>=0 and tonumber<=255))) or
      (test("^[0-9a-fA-F:]+$") and contains(":"))' >/dev/null 2>&1; then
        fail '出口查询未返回有效 IP 地址，未保存配置。'; return 1
    fi
    ui_line '1;32' "SOCKS TCP / HTTPS 测试通过，当前出口 IP：${result}"
    say '请与你购买的出口信息核对；这不代表 UDP 或客户端完整链路已验证。'
}
parse_quick_endpoint() {
    # Credentials arrive only on stdin. Everything after the username's colon
    # belongs to the password; bracket IPv6 to distinguish it from delimiters.
    jq -Rse '
      capture("^(?<host>\\[[0-9a-fA-F:]+\\]|[^:\\[\\]]+):(?<port>[0-9]{1,5}):(?<username>[^:]+):(?<password>.+)$") |
      .host |= (ltrimstr("[") | rtrimstr("]")) |
      .port |= tonumber | .udp = false
    ' 2>/dev/null
}
ask_endpoint() {
    local host port user password=''
    ui_section 'SOCKS5 连接信息'
    ui_option 1 '快捷配置（默认）：粘贴 IP:端口:用户名:密码'
    ui_option 2 '逐项输入：分别填写地址、端口和认证信息'
    ask '请选择配置方式 [1-2]' 1 || return 1
    case $REPLY in
        1)
            say '  格式：IP:端口:用户名:密码（IPv6 地址加方括号）'
            say '  示例：192.0.2.10:1080:example-user:example-pass'
            say '  用户名含冒号，或使用无认证 / IP 白名单时，请选逐项输入。'
            ask '粘贴 SOCKS 连接信息（直接显示）' || return 1
            if ! printf '%s' "$REPLY" | parse_quick_endpoint > "$TASK_DIR/endpoint.json"; then
                REPLY=''
                fail '格式不正确，请使用 IP:端口:用户名:密码，或选择逐项输入。'; return 1
            fi
            REPLY=''
            validate_endpoint "$TASK_DIR/endpoint.json" || { fail '地址、端口或认证信息无效；端口应为 1—65535。'; return 1; }
            probe_socks "$TASK_DIR/endpoint.json"
            return $?;;
        2) ;;
        *) fail '请选择 1 或 2。'; return 1;;
    esac
    say '  请分别填写地址、端口和认证信息。'
    ask 'SOCKS 地址（只填 IP 或域名）' || return 1; host=$REPLY
    host=${host#[}; host=${host%]}
    ask 'SOCKS 端口' 1080 || return 1; port=$REPLY
    [[ $port =~ ^[0-9]{1,5}$ ]] || { fail '端口应为 1—65535 的整数。'; return 1; }
    ask '用户名（无认证 / IP 白名单直接回车）' || return 1; user=$REPLY
    if [[ -n $user ]]; then
        secret_read '密码（直接显示）' || return 1
        password=$REPLY; REPLY=''
    fi
    # jq consumes fields over stdin; do not pass credentials using --arg.
    printf '%s\n' "$host" "$port" "$user" "$password" | jq -Rn '
      [inputs] | {host:.[0],port:(.[1]|tonumber),username:.[2],password:.[3],udp:false}
    ' > "$TASK_DIR/endpoint.json" || return 1
    unset password user
    probe_socks "$TASK_DIR/endpoint.json"
}

hy2_read_json() {
    "$V2BX_BINARY" hy2-config-json -c "$1" 2>/dev/null
}

# HY2 uses a node-local config instead of inbound-tag routing. Keep the shared
# source untouched and store enough private state to verify/undo our changes.
hy2_filter() {
cat <<'JQ'
def require($ok): if $ok then . else error("unsafe HY2 configuration") end;
def managed($original; $e; $tag):
  $original |
  require(type=="object" and (has("v2bxSocksHelper")|not)) |
  require((.acl // {} | type)=="object" and (.acl.file // "")=="") |
  require((.acl.inline // [] | type)=="array") |
  require(all((.acl.inline // [])[]; type=="string" and test("^(direct|reject)\\([^\\r\\n]+\\)$"))) |
  require((.outbounds // [] | type)=="array" and all((.outbounds // [])[]; .type=="direct" and .name!=$tag)) |
  .disableUDP=($e.udp|not) |
  .outbounds=([{name:$tag,type:"socks5",socks5:({addr:
    ((if ($e.host|contains(":")) then "["+$e.host+"]" else $e.host end)+":"+($e.port|tostring))} +
    (if $e.username=="" then {} else {username:$e.username,password:$e.password} end))}] + (.outbounds // [])) |
  .acl.inline=([(.acl.inline // [])[] |
    if startswith("direct(") then $tag+"("+ltrimstr("direct(") else . end] + [$tag+"(all)"]) |
  .v2bxSocksHelper={schema:1,tag:$tag,original:$original,endpoint:$e};
. as $current |
(if has("v2bxSocksHelper") then
  .v2bxSocksHelper as $m |
  require($m.schema==1 and $m.tag==$tag and ($m.endpoint|type)=="object") |
  require($current==managed($m.original;$m.endpoint;$tag)) | $m.original
else require($action!="remove") | . end) as $original |
if $action=="remove" then $original elif $action=="view" then $current else managed($original;$endpoint[0];$tag) end
JQ
}

hy2_prepare_candidate() {
    local action=$1 endpoint=${2:-} source target other
    source=$(jq -r '.node.Hysteria2ConfigPath // ""' "$TASK_DIR/selection.json") || return 1
    [[ -n $source ]] || { fail 'HY2 节点未设置 Hysteria2ConfigPath。'; return 1; }
    [[ $source == /* ]] || source="$WORK_DIR/$source"
    safe_path "$source" || { fail 'HY2 配置不是普通文件或路径不受支持。'; return 1; }
    cp "$source" "$TASK_DIR/hy2-source.before" || return 1
    if ! hy2_read_json "$TASK_DIR/hy2-source.before" > "$TASK_DIR/hy2-input.json"; then
        fail '无法读取 HY2 配置：需要带 hy2-config-json 命令的配套新版内核，且配置须为有效的单文档 YAML/JSON。'; return 1
    fi
    target="${CONFIG_PATH%/*}/hy2-node-${TAG}.json"
    [[ $source == "$target" || ( ! -e $target && ! -L $target ) ]] || {
        fail 'HY2 独立配置目标已存在，未覆盖。'; return 1;
    }
    [[ $source == "$target" || $action != remove ]] || { fail '此节点没有助手管理的 HY2 SOCKS 出口。'; return 1; }
    # A managed file must belong exclusively to this node.
    if ! jq -e --arg source "$target" --arg work "$WORK_DIR" --argjson i "$HY2_NODE_INDEX" '
      all(.Nodes|to_entries[]; .key==$i or
        ((.value.Hysteria2ConfigPath // "") as $p |
         (if ($p|startswith("/")) then $p else $work+"/"+$p end)!=$source))
    ' "$TASK_DIR/config.before" >/dev/null; then
        fail '多个节点共用此 HY2 独立配置，不能安全修改。'; return 1
    fi
    while IFS= read -r other; do
        [[ $other == /* ]] || other="$WORK_DIR/$other"
        [[ ! -e $target || ! $other -ef $target ]] || {
            fail '其他节点通过别名共用此 HY2 独立配置，未修改。'; return 1;
        }
    done < <(jq -r --argjson i "$HY2_NODE_INDEX" '.Nodes|to_entries[]|select(.key!=$i)|.value.Hysteria2ConfigPath // empty' "$TASK_DIR/config.before")
    FILES=("$CONFIG_PATH" "$target")
    cp "$TASK_DIR/config.before" "$TASK_DIR/0.before" || return 1
    if [[ -e $target ]]; then
        safe_path "$target" && cp "$target" "$TASK_DIR/1.before" || return 1
    else
        : > "$TASK_DIR/1.before"; : > "$TASK_DIR/1.absent"
    fi
    jq -n --arg path "$source" --arg sha "$(hash_file "$TASK_DIR/hy2-source.before")" '{path:$path,sha:$sha}' > "$TASK_DIR/hy2-source.json" || return 1
    hy2_filter > "$TASK_DIR/hy2-transform.jq"
    [[ -n $endpoint ]] || { printf '[]\n' > "$TASK_DIR/hy2-empty-endpoint.json"; endpoint="$TASK_DIR/hy2-empty-endpoint.json"; }
    if ! jq --slurpfile endpoint "$endpoint" --arg tag "$TAG" --arg action "$action" \
        -f "$TASK_DIR/hy2-transform.jq" "$TASK_DIR/hy2-input.json" > "$TASK_DIR/1.after" 2>/dev/null; then
        fail 'HY2 配置不适合自动修改：外部 ACL、自定义代理出站或已被人工修改的助手规则须先手动处理。'; return 1
    fi
    jq --argjson i "$HY2_NODE_INDEX" --arg path "$target" '.Nodes[$i].Hysteria2ConfigPath=$path' \
        "$TASK_DIR/config.before" > "$TASK_DIR/0.after"
}

hy2_show_socks() {
    local path tag=$2
    path=$1
    [[ -n $path ]] || { say '  无法读取：HY2 节点没有配置文件路径。'; return 0; }
    [[ $path == /* ]] || path="$WORK_DIR/$path"
    if ! safe_path "$path" || ! hy2_read_json "$path" |
      jq --arg tag "$tag" --arg action view --slurpfile endpoint /dev/null "$(hy2_filter)" 2>/dev/null |
      jq -r --arg tag "$tag" '
      def text: tostring|gsub("[\\x00-\\x1f\\x7f]";" ");
      if .v2bxSocksHelper.tag!=$tag then "  未找到本助手为此节点配置的 SOCKS 出口。"
      else .v2bxSocksHelper.endpoint as $e |
        "  SOCKS 地址：\($e.host|text)", "  端口：\($e.port|text)",
        (if $e.username=="" then "  认证：无账号 / IP 白名单" else
          "  用户名：\($e.username|text)", "  密码：******（已设置）" end),
        (if .disableUDP then "  UDP：阻断" else "  UDP：允许（尚未验证 SOCKS 的 UDP 可用性）" end)
      end' 2>/dev/null; then
        say '  无法读取 HY2 配置；请检查文件及内核是否支持 hy2-config-json。'
    fi
}

prepare_candidate() {
    local index=$1 ci ref other i
    rm -f "$TASK_DIR/0.absent" "$TASK_DIR/1.absent" "$TASK_DIR/hy2-source.json"
    cp "$CONFIG_PATH" "$TASK_DIR/config.before" || return 1
    CONFIG_SHA=$(hash_file "$TASK_DIR/config.before") || return 1
    jq -e --argjson n "$index" '
      . as $m | .Nodes[$n] as $node |
      if ($node|type)!="object" then error("node") else
      [.Cores|to_entries[]|select((if (.value.Name // "")=="" then .value.Type else .value.Name end)==$node.Core)] as $cs |
      if ($cs|length)!=1 then error("core") else
      {index:$cs[0].key,kind:$cs[0].value.Type,core:$cs[0].value,node:$node,
       tag:(if ($node.Name // "")!="" then $node.Name else "["+$node.ApiHost+"]-"+($node.NodeType|ascii_downcase)+":"+($node.NodeID|tostring) end)} end end
    ' "$TASK_DIR/config.before" > "$TASK_DIR/selection.json" 2>/dev/null || { fail '节点或内核标识不明确。'; return 1; }
    CORE_KIND=$(jq -r '.kind' "$TASK_DIR/selection.json")
    ci=$(jq -r '.index' "$TASK_DIR/selection.json")
    NODE_TAG=$(jq -r '.tag' "$TASK_DIR/selection.json")
    [[ $CORE_KIND == xray || $CORE_KIND == sing || $CORE_KIND == hysteria2 ]] || { fail '助手暂未适配此内核。'; return 1; }
    jq -e --slurpfile s "$TASK_DIR/selection.json" '
      [.Nodes[] | (if (.Name // "")!="" then .Name else "["+.ApiHost+"]-"+(.NodeType|ascii_downcase)+":"+(.NodeID|tostring) end) | select(.==$s[0].tag)] | length==1
    ' "$TASK_DIR/config.before" >/dev/null 2>&1 || { fail '多个节点的入站标识相同，不能安全区分。'; return 1; }
    TAG="v2bx-socks-$(printf '%s' "$NODE_TAG" | hash_text)"
    FILES=()
    if [[ $CORE_KIND == hysteria2 ]]; then
        # HY2 ACL outbound names must match \w+, unlike Xray/sing tags.
        TAG=${TAG//-/_}
        return 0
    fi
    if [[ $CORE_KIND == xray ]]; then
        ref=$(jq -r '.core.OutboundConfigPath // ""' "$TASK_DIR/selection.json"); FILES+=("$ref")
        ref=$(jq -r '.core.RouteConfigPath // ""' "$TASK_DIR/selection.json"); FILES+=("$ref")
    else
        ref=$(jq -r '.core.OriginalPath // ""' "$TASK_DIR/selection.json"); FILES+=("$ref")
    fi
    for ((i=0;i<${#FILES[@]};i++)); do
        ref=${FILES[$i]}
        [[ -n $ref ]] || { fail '内核尚未配置出站文件路径，请先使用原脚本生成节点配置。'; return 1; }
        [[ $ref == /* ]] || ref="$WORK_DIR/$ref"
        safe_path "$ref" && valid_json "$ref" && [[ $ref != "$CONFIG_PATH" ]] || { fail '出站或路由不是普通标准 JSON 文件。'; return 1; }
        FILES[$i]=$ref
        cp "$ref" "$TASK_DIR/$i.before" || return 1
        # Refuse aliases shared with another core, even if it uses a different field.
        while IFS= read -r other; do
            [[ -n $other ]] || continue
            [[ $other == /* ]] || other="$WORK_DIR/$other"
            [[ $other != "$ref" ]] || { fail '多个内核共用出站文件，助手不自动修改。'; return 1; }
        done < <(jq -r --argjson ci "$ci" '.Cores|to_entries[]|select(.key!=$ci)|.value|[.OriginalPath,.OutboundConfigPath,.RouteConfigPath,.DnsConfigPath,.InboundConfigPath][]|select(type=="string" and length>0)' "$TASK_DIR/config.before")
    done
    [[ ${#FILES[@]} == 1 || ${FILES[0]} != "${FILES[1]}" ]] || { fail '出站与路由不能共用同一文件。'; return 1; }
    if [[ $CORE_KIND == xray ]]; then
        jq -n --slurpfile out "$TASK_DIR/0.before" --slurpfile route "$TASK_DIR/1.before" '{out:$out[0],route:$route[0]}' > "$TASK_DIR/input.json" || return 1
    else
        jq '{origin:.,out:(.outbounds // []),route:(.route // {})}' "$TASK_DIR/0.before" > "$TASK_DIR/input.json" || return 1
    fi
}
build_candidate() {
    local index=$1 endpoint=$2
    prepare_candidate "$index" || return 1
    if [[ $CORE_KIND == hysteria2 ]]; then
        HY2_NODE_INDEX=$index
        hy2_prepare_candidate apply "$endpoint"; return $?
    fi
    transform_filter > "$TASK_DIR/transform.jq"
    if ! jq --slurpfile endpoint "$endpoint" --slurpfile selection "$TASK_DIR/selection.json" \
        --arg tag "$TAG" -f "$TASK_DIR/transform.jq" "$TASK_DIR/input.json" \
        > "$TASK_DIR/generated.json" 2> "$TASK_DIR/transform-error"; then
        fail '现有路由不适合自动修改：请确认没有复杂分流、负载均衡、重复出站标识或无效 DNS 设置。'; return 1
    fi
    write_candidate
}
write_candidate() {
    if [[ $CORE_KIND == xray ]]; then
        jq '.out' "$TASK_DIR/generated.json" > "$TASK_DIR/0.after" || return 1
        jq '.route' "$TASK_DIR/generated.json" > "$TASK_DIR/1.after" || return 1
    else
        jq '.origin' "$TASK_DIR/generated.json" > "$TASK_DIR/0.after" || return 1
    fi
}
transform_filter() {
cat <<'JQ'
def require($ok): if $ok then . else error("unsupported configuration") end;
. as $input | $selection[0] as $s | $endpoint[0] as $e |
($s.kind=="sing") as $sing | $s.tag as $in |
(if $sing then "outbound" else "outboundTag" end) as $ok |
(if $sing then "inbound" else "inboundTag" end) as $ik |
(if $sing then "type" else "protocol" end) as $pk |
require((.out|type)=="array" and (.route|type)=="object") |
require(all(.out[]; type=="object")) |
require((.route.balancers // [] | length)==0) |
require(([.out[].tag|select(.!=null)]|length)==([.out[].tag|select(.!=null)]|unique|length)) |
[.out[]|select(.[$pk]=="block" or .[$pk]=="blackhole")|.tag] as $blocks |
(.out|any(.tag==$tag)) as $managed |
(.route.rules // []) as $rules | require(($rules|type)=="array" and all($rules[];type=="object")) |
require(all($rules[]; if .[$ok]==$tag or .[$ok]==($tag+"-udp") then .[$ik]==[$in] else true end)) |
[$rules[] | select(.[$ok]!=$tag and .[$ok]!=($tag+"-udp")) |
 select(($sing and $managed and .=={inbound:[$in],network:"udp",action:"reject"})|not)] as $kept |
def pass_rule:
 . as $r | ($blocks|index($r[$ok]))!=null or
 ($sing and (.action=="reject" or .action=="sniff")) or
 ((.[$ok] // "" | startswith("v2bx-socks-")) and (.[$ik]|type)=="array" and (.[$ik]|index($in))==null);
def fallback:
 ((keys - (if $sing then ["outbound","network","action"] else ["outboundTag","network","type"] end))|length)==0 and
 (.[$ok]|type)=="string" and (.[$ok]|length)>0 and
 ((has("network")|not) or ((.network | if type=="string" then split(",") else . end | sort)==["tcp","udp"])) and
 (.action // "route")=="route" and ($sing or (.type // "field")=="field");
[$kept|to_entries[]|select(.value|pass_rule|not)] as $terminal |
require(($terminal|length)==0 or (($terminal|length)==1 and $terminal[0].key==($kept|length)-1 and ($terminal[0].value|fallback))) |
(if ($terminal|length)==0 then ($kept|length) else $terminal[0].key end) as $at |
([if $e.udp then empty elif $sing then {inbound:[$in],network:"udp",action:"reject"}
 else {type:"field",inboundTag:[$in],network:"udp",outboundTag:($tag+"-udp")} end,
 if $sing then {inbound:[$in],action:"route",outbound:$tag}
 else {type:"field",inboundTag:[$in],network:"tcp,udp",outboundTag:$tag} end]) as $new |
.route.rules=($kept[:$at]+$new+$kept[$at:]) |
.out=[.out[]|select(.tag!=$tag and .tag!=($tag+"-udp"))] |
if (.out|length)==0 then .out=[if $sing then {tag:"v2bx-socks-default",type:"direct"} else {tag:"v2bx-socks-default",protocol:"freedom"} end] else . end |
if $sing then
 {type:"socks",tag:$tag,server:$e.host,server_port:$e.port,version:"5"} as $base |
 ($base + (if $e.username=="" then {} else {username:$e.username,password:$e.password} end) +
 (if $e.udp then {} else {network:"tcp"} end)) as $out |
 (if ($e.host|test("^[0-9.]+$|:")) or .route.default_domain_resolver then $out else
  [.origin.dns.servers[]? | select(.tag and .type!="fakeip" and .address!="fakeip") | .tag] as $dns |
  if ($dns|length)==0 then error("no DNS resolver") else $out+{domain_resolver:{server:$dns[0],strategy:"prefer_ipv4"}} end end) as $resolved |
 .out+=[$resolved] | .origin.outbounds=.out | .origin.route=.route
else
 ({address:$e.host,port:$e.port} + (if $e.username=="" then {} else {users:[{user:$e.username,pass:$e.password}]} end)) as $server |
 .out += [{tag:$tag,protocol:"socks",settings:{servers:[$server]}}] |
 if $e.udp then . else .out += [{tag:($tag+"-udp"),protocol:"blackhole"}] end
end
JQ
}

build_remove_candidate() {
    prepare_candidate "$1" || return 1
    if [[ $CORE_KIND == hysteria2 ]]; then
        HY2_NODE_INDEX=$1
        hy2_prepare_candidate remove; return $?
    fi
    remove_filter > "$TASK_DIR/remove.jq"
    if ! jq --slurpfile selection "$TASK_DIR/selection.json" --arg tag "$TAG" \
        -f "$TASK_DIR/remove.jq" "$TASK_DIR/input.json" > "$TASK_DIR/generated.json" \
        2> "$TASK_DIR/transform-error"; then
        fail '未找到可删除的助手 SOCKS 配置，或存在共享引用、非标准规则、重复标识及无效默认出口；未修改配置。'
        return 1
    fi
    write_candidate
}
remove_filter() {
cat <<'JQ'
def require($ok): if $ok then . else error("unsafe removal") end;
$selection[0] as $s | ($s.kind=="sing") as $sing | $s.tag as $in |
(if $sing then "outbound" else "outboundTag" end) as $ok |
(if $sing then "type" else "protocol" end) as $pk |
(if $sing then {inbound:[$in],action:"route",outbound:$tag}
 else {type:"field",inboundTag:[$in],network:"tcp,udp",outboundTag:$tag} end) as $node_rule |
(if $sing then {inbound:[$in],network:"udp",action:"reject"}
 else {type:"field",inboundTag:[$in],network:"udp",outboundTag:($tag+"-udp")} end) as $udp_rule |
def managed: .tag==$tag or .tag==($tag+"-udp");
require((.out|type)=="array" and all(.out[]; type=="object") and (.route|type)=="object") |
require(([.out[].tag|select(.!=null)]|length)==([.out[].tag|select(.!=null)]|unique|length)) |
require(all(.out[]; if .tag==$tag then .[$pk]=="socks"
 elif .tag==($tag+"-udp") then (if $sing then .type=="block" else .protocol=="blackhole" end) else true end)) |
(.route.rules // []) as $rules |
require(($rules|type)=="array" and all($rules[]; type=="object")) |
require(any(.out[]; managed) or any($rules[]; .[$ok]==$tag or .[$ok]==($tag+"-udp"))) |
require(all($rules[]; if .[$ok]==$tag then .==$node_rule
 elif .[$ok]==($tag+"-udp") then .==$udp_rule else true end)) |
require((.route.balancers // [] | length)==0) |
.out |= map(select(managed|not)) |
.route.rules=[$rules[] | select(.!=$node_rule and .!=$udp_rule)] |
require((.out|length)>0 and (.out[0][$pk]!="socks" or (.out[0].tag // "" | startswith("v2bx-socks-") | not))) |
(if $sing then .origin.outbounds=.out | .origin.route=.route else . end) |
# Catch final, detour, selectors, nested rules and other references left behind.
require([.. | strings | select(.==$tag or .==($tag+"-udp"))] | length==0)
JQ
}

check_drift() {
    local i current
    current=$(hash_file "$CONFIG_PATH") || return 1
    [[ $current == "$CONFIG_SHA" ]] || return 1
    for ((i=0;i<${#FILES[@]};i++)); do
        if [[ -f $TASK_DIR/$i.absent ]]; then
            [[ ! -e ${FILES[$i]} && ! -L ${FILES[$i]} ]] || return 1
        else
            [[ $(hash_file "${FILES[$i]}") == "$(hash_file "$TASK_DIR/$i.before")" ]] || return 1
        fi
    done
    if [[ -f $TASK_DIR/hy2-source.json ]]; then
        [[ $(hash_file "$(jq -r .path "$TASK_DIR/hy2-source.json")") == "$(jq -r .sha "$TASK_DIR/hy2-source.json")" ]] || return 1
    fi
}
tx_status() {
    jq --arg status "$1" '.status=$status' "$TX_DIR/manifest.json" > "$TASK_DIR/manifest.next" || return 1
    atomic_copy "$TASK_DIR/manifest.next" "$TX_DIR/manifest.json"
}
tx_prepare() {
    local i mode file_uid file_gid before after mode_decimal absent config_after=$CONFIG_SHA
    [[ ! -L $BACKUP_ROOT ]] || return 1
    mkdir -p "$BACKUP_ROOT" && chmod 700 "$BACKUP_ROOT" || return 1
    TX_DIR=$(mktemp -d "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-XXXXXX") || return 1
    for ((i=0;i<${#FILES[@]};i++)); do
        [[ ${FILES[$i]} != "$CONFIG_PATH" ]] || config_after=$(hash_file "$TASK_DIR/$i.after") || return 1
    done
    jq -n --arg config "$CONFIG_PATH" --arg sha "$CONFIG_SHA" --arg config_after "$config_after" \
        --slurpfile s "$TASK_DIR/selection.json" \
        '{schema:3,status:"prepared",config:$config,config_sha:$sha,config_after:$config_after,label:($s[0].kind+" / 节点 "+($s[0].node.NodeID|tostring)),files:[]}' \
        > "$TASK_DIR/manifest.next" || return 1
    for ((i=0;i<${#FILES[@]};i++)); do
        absent=false
        if [[ -f $TASK_DIR/$i.absent ]]; then
            safe_target "${FILES[$i]}" && [[ ! -e ${FILES[$i]} ]] || return 1
            absent=true
            read -r mode file_uid file_gid < <(metadata "$CONFIG_PATH")
            mode=600
        else
            read -r mode file_uid file_gid < <(metadata "${FILES[$i]}")
        fi
        [[ $mode =~ ^[0-7]+$ && $file_uid =~ ^[0-9]+$ && $file_gid =~ ^[0-9]+$ ]] || return 1
        mode_decimal=$((8#$mode))
        before=$(hash_file "$TASK_DIR/$i.before") && after=$(hash_file "$TASK_DIR/$i.after") || return 1
        atomic_copy "$TASK_DIR/$i.before" "$TX_DIR/$i.bak" || return 1
        jq --arg path "${FILES[$i]}" --arg before "$before" --arg after "$after" --arg backup "$i.bak" \
            --argjson mode "$mode_decimal" --argjson uid "$file_uid" --argjson gid "$file_gid" \
            --argjson absent "$absent" \
            '.files += [{path:$path,before:$before,after:$after,backup:$backup,mode:$mode,uid:$uid,gid:$gid,absent:$absent}]' \
            "$TASK_DIR/manifest.next" > "$TASK_DIR/manifest.add" || return 1
        mv "$TASK_DIR/manifest.add" "$TASK_DIR/manifest.next" || return 1
    done
    atomic_copy "$TASK_DIR/manifest.next" "$TX_DIR/manifest.json"
}
restore_check() {
    local interrupted=${1:-false} path before after backup mode file_uid file_gid current expected_config old_config absent
    jq -e '
      (.schema==1 or .schema==2 or .schema==3) and (.files|type=="array" and length>0) and
      all(.files[]; (.path|type=="string") and (.backup|test("^[0-9]+\\.bak$")) and
          (.mode|type=="number") and (.uid|type=="number") and (.gid|type=="number") and
          ((.absent // false)|type=="boolean"))
    ' "$TX_DIR/manifest.json" >/dev/null 2>&1 || { fail '备份格式不正确。'; return 1; }
    expected_config=$(jq -r '.config_after // .config_sha // ""' "$TX_DIR/manifest.json")
    old_config=$(jq -r '.config_sha // ""' "$TX_DIR/manifest.json")
    current=$(hash_file "$CONFIG_PATH") || return 1
    if [[ -n $expected_config && $current != "$expected_config" && ( $interrupted != true || $current != "$old_config" ) ]]; then fail '主配置已被其他操作修改，不能自动恢复旧备份。'; return 1; fi
    while IFS=$'\t' read -r path before after backup mode file_uid file_gid absent; do
        safe_target "$path" || return 1
        if [[ -e $path ]]; then current=$(hash_file "$path") || return 1
        else current=absent; fi
        if [[ $current != "$after" && ( $interrupted != true || ( $current != "$before" && ( $absent != true || $current != absent ) ) ) ]]; then
            fail "配置已被其他操作改动，拒绝覆盖：$path"; return 1
        fi
        [[ $(hash_file "$TX_DIR/$backup") == "$before" ]] || { fail '备份不完整或已损坏。'; return 1; }
    done < <(jq -r '.files[]|[.path,.before,.after,.backup,.mode,.uid,.gid,(.absent // false)]|@tsv' "$TX_DIR/manifest.json")
}
restore_files() {
    local path backup mode file_uid file_gid octal absent
    while IFS=$'\t' read -r path backup mode file_uid file_gid absent; do
        if [[ $absent == true ]]; then
            safe_target "$path" && rm -f -- "$path" || return 1
            continue
        fi
        printf -v octal '%o' "$mode"
        atomic_copy "$TX_DIR/$backup" "$path" "$octal" "$file_uid:$file_gid" || return 1
    done < <(jq -r '.files[]|[.path,.backup,.mode,.uid,.gid,(.absent // false)]|@tsv' "$TX_DIR/manifest.json")
}
rollback() {
    local status
    [[ -n $TX_DIR && -f $TX_DIR/manifest.json ]] || return 0
    status=$(jq -r '.status' "$TX_DIR/manifest.json") || return 1
    [[ $status != applied && $status != rolled_back && $status != cancelled && $status != restored ]] || { TX_DIR=''; TX_ARMED=false; return 0; }
    service_stop || { fail "无法停止服务，请从菜单 5 恢复备份：$TX_DIR"; return 1; }
    if [[ $status == prepared ]]; then
        tx_status cancelled || return 1
        say '未写入配置，已取消本次应用。'
    elif restore_check true && restore_files && tx_status rolled_back; then
        say '已恢复修改前的配置。'
    else
        tx_status recovery_required || true
        fail "自动恢复未完成，服务保持停止。请核对配置并通过菜单 5 恢复：$TX_DIR"; return 1
    fi
    service_start_check || say '原配置已保留，但服务尚未稳定运行，请检查面板和节点。'
    TX_DIR=''
    TX_ARMED=false
}
apply_candidate() {
    local i action=${1:-apply}
    check_drift || { fail '填写期间配置发生变化，请重新进入菜单。'; return 1; }
    tx_prepare || { fail '无法完成备份，未写入节点配置。'; TX_DIR=''; return 1; }
    TX_ARMED=true
    if ! service_stop || ! check_drift || ! tx_status writing; then rollback; return 1; fi
    for ((i=0;i<${#FILES[@]};i++)); do
        if ! atomic_copy "$TASK_DIR/$i.after" "${FILES[$i]}"; then rollback; return 1; fi
    done
    if ! tx_status checking || ! service_start_check; then
        say '服务未通过启动检查，正在恢复原配置。'
        rollback; return 1
    fi
    tx_status applied || { rollback; return 1; }
    say "配置已保存，服务已持续运行并有节点监听。备份：$TX_DIR"
    TX_DIR=''
    TX_ARMED=false
    if [[ $action == remove ]]; then
        say '所选节点的 SOCKS 出口已删除，已恢复原有默认路由（通常为 VPS 直连）。请用客户端验证连接及出口 IP。'
    else
        say '请用客户端连接该节点，确认出口 IP 与 SOCKS 测试一致。'
    fi
}

backup_list() {
    local manifest status
    BACKUPS=()
    [[ -d $BACKUP_ROOT && ! -L $BACKUP_ROOT ]] || return 0
    for manifest in "$BACKUP_ROOT"/*/manifest.json; do
        [[ -f $manifest && ! -L $manifest ]] || continue
        status=$(jq -r '.status' "$manifest") || return 1
        case $status in restored|rolled_back|cancelled) continue;; esac
        BACKUPS+=("${manifest%/*}")
    done
}
pending_check() {
    local dir
    backup_list || return 1
    [[ ${#BACKUPS[@]} -gt 0 ]] || return 0
    for dir in "${BACKUPS[@]}"; do
        [[ $(jq -r '.status' "$dir/manifest.json") == applied ]] || { fail '发现未完成的操作，请先选择 5 恢复备份。'; return 1; }
    done
}
restore_menu() {
    local i n interrupted=false selected status
    TX_ARMED=false
    backup_list || return 1
    [[ ${#BACKUPS[@]} -gt 0 ]] || { say '暂无可恢复的备份。'; return 0; }
    for ((i=${#BACKUPS[@]}-1;i>=0;i--)); do
        n=$((${#BACKUPS[@]}-i)); selected=${BACKUPS[$i]}
        printf '%s. %s · %s\n' "$n" "${selected##*/}" "$(jq -r '.label // .status' "$selected/manifest.json")"
    done
    ask '选择备份序号' 1 || return 1
    [[ $REPLY =~ ^[1-9][0-9]*$ && ${#REPLY} -le 4 ]] || return 1
    n=$((10#$REPLY)); ((n<=${#BACKUPS[@]})) || return 1
    TX_DIR=${BACKUPS[$((${#BACKUPS[@]}-n))]}
    status=$(jq -r '.status' "$TX_DIR/manifest.json")
    [[ $status == applied ]] || interrupted=true
    if ! restore_check "$interrupted"; then TX_DIR=''; return 1; fi
    if ! confirm '恢复此备份并短暂重启整个 V2bX 服务'; then TX_DIR=''; return 0; fi
    submit_job restore
}
restore_candidate() {
    local interrupted=${1:-false}
    TX_ARMED=true
    if ! service_stop; then TX_DIR=''; return 1; fi
    if ! restore_check "$interrupted"; then service_start_check || true; TX_DIR=''; return 1; fi
    if ! tx_status restoring || ! restore_files || ! tx_status restored; then
        tx_status recovery_required || true
        fail "恢复尚未完成，服务保持停止。重新运行并选择 5 继续恢复：$TX_DIR"
        TX_DIR=''; return 1
    fi
    TX_DIR=''
    TX_ARMED=false
    if service_start_check; then say '备份已恢复，服务已运行。'; else say '备份已恢复，但原服务未正常运行，请检查面板和节点。'; return 1; fi
}
show_socks_config() {
    local count i selection kind node_tag tag out_path route_path
    count=$(jq -er '.Nodes | if type=="array" then length else error("nodes") end' "$CONFIG_PATH" 2>/dev/null) || {
        fail '无法读取节点列表。'; return 1;
    }
    say '当前 SOCKS 出口配置（密码隐藏）'
    if [[ $count == 0 ]]; then say '暂无节点。'; return 0; fi
    for ((i=0;i<count;i++)); do
        say ''
        jq -r --argjson n "$i" '
          def text: if type=="string" or type=="number" then tostring|gsub("[\\x00-\\x1f\\x7f]";" ") else "未知" end;
          .Nodes[$n] | "节点 ID \(.NodeID|text) · \(.NodeType|text) · 内核 \(.Core|text)"
        ' "$CONFIG_PATH" 2>/dev/null || return 1
        selection=$(jq -ce --argjson n "$i" '
          .Nodes[$n] as $node |
          [.Cores[]|select((if (.Name // "")=="" then .Type else .Name end)==$node.Core)] as $cores |
          if ($cores|length)!=1 then error("core") else $cores[0] as $core |
          {kind:$core.Type,
           tag:(if ($node.Name // "")!="" then $node.Name else "["+$node.ApiHost+"]-"+($node.NodeType|ascii_downcase)+":"+($node.NodeID|tostring) end),
           out:(if $core.Type=="sing" then $core.OriginalPath else $core.OutboundConfigPath end),
           route:(if $core.Type=="sing" then $core.OriginalPath else $core.RouteConfigPath end),
           hy2:$node.Hysteria2ConfigPath} end
        ' "$CONFIG_PATH" 2>/dev/null) || { say '  无法读取：节点或内核标识不明确。'; continue; }
        kind=$(printf '%s' "$selection" | jq -r '.kind')
        if [[ $kind == hysteria2 ]]; then
            node_tag=$(printf '%s' "$selection" | jq -r '.tag')
            tag="v2bx-socks-$(printf '%s' "$node_tag" | hash_text)"
            tag=${tag//-/_}
            hy2_show_socks "$(printf '%s' "$selection" | jq -r '.hy2 // ""')" "$tag"
            continue
        fi
        [[ $kind == xray || $kind == sing ]] || { say '  暂不支持查看此内核的 SOCKS 配置。'; continue; }
        out_path=$(printf '%s' "$selection" | jq -r '.out // ""')
        route_path=$(printf '%s' "$selection" | jq -r '.route // ""')
        if [[ -z $out_path || -z $route_path ]]; then
            say '  无法读取：内核没有配置出站或路由文件路径。'; continue
        fi
        [[ $out_path == /* ]] || out_path="$WORK_DIR/$out_path"
        [[ $route_path == /* ]] || route_path="$WORK_DIR/$route_path"
        if ! safe_path "$out_path" || ! valid_json "$out_path" || ! safe_path "$route_path" || ! valid_json "$route_path"; then
            say '  无法读取：出站或路由文件缺失，或不是普通标准 JSON 文件。'; continue
        fi
        node_tag=$(printf '%s' "$selection" | jq -r '.tag')
        tag="v2bx-socks-$(printf '%s' "$node_tag" | hash_text)"
        # Read source files directly. Passwords and API keys never enter command arguments or output.
        if ! jq -nr --slurpfile config "$CONFIG_PATH" --slurpfile out "$out_path" --slurpfile route "$route_path" \
            --argjson n "$i" --arg kind "$kind" --arg tag "$tag" "$(socks_view_filter)" 2>/dev/null; then
            say '  无法读取：出站或路由配置格式异常。'
        fi
    done
    say ''
    say '以上为当前文件中保存的设置；查看不会测试连通性。可用菜单 2 测试 SOCKS。'
}
socks_view_filter() {
cat <<'JQ'
def text: if type=="string" or type=="number" then tostring|gsub("[\\x00-\\x1f\\x7f]";" ") else "未设置" end;
($kind=="sing") as $sing | $config[0].Nodes[$n] as $node |
(if ($node.Name // "")!="" then $node.Name else "["+$node.ApiHost+"]-"+($node.NodeType|ascii_downcase)+":"+($node.NodeID|tostring) end) as $in |
(if $sing then ($out[0].outbounds // []) else $out[0] end) as $outs |
(if $sing then ($route[0].route.rules // []) else ($route[0].rules // []) end) as $rules |
if ($outs|type)!="array" or ($rules|type)!="array" then error("format") else
[$outs[] | select(.tag==$tag)] as $matches |
if ($matches|length)==0 then
  "  未找到本助手为此节点配置的 SOCKS 出口。",
  (if any($outs[]; (.protocol // .type)=="socks") then "  此内核还有其他 SOCKS 出站，可能属于其他节点或自定义分流。" else empty end)
elif ($matches|length)!=1 then "  出站标识重复，无法确定此节点的 SOCKS 配置。"
else $matches[0] as $proxy |
if ($proxy.protocol // $proxy.type)!="socks" then "  原节点出站已被修改为非 SOCKS 类型，请检查配置。" else
(if $sing then {inbound:[$in],action:"route",outbound:$tag}
 else {type:"field",inboundTag:[$in],network:"tcp,udp",outboundTag:$tag} end) as $expected |
([$rules|to_entries[]|select(.value==$expected)|.key][0] // -1) as $route_at |
(if $sing then {inbound:[$in],network:"udp",action:"reject"}
 else {type:"field",inboundTag:[$in],network:"udp",outboundTag:($tag+"-udp")} end) as $blocked |
([$rules|to_entries[]|select(.value==$blocked)|.key][0] // -1) as $block_at |
(if $sing then true else any($outs[]; .tag==($tag+"-udp") and .protocol=="blackhole") end) as $block_exists |
"  路由：" + (if $route_at>=0 then "已找到节点专用规则（其他分流规则仍可能影响流量）"
 else "未找到标准节点规则，出站虽已保存但是否使用需检查路由" end),
"  UDP：" + (if $route_at<0 then "无法确认，请检查路由"
 elif ($block_at>=0 and $block_at<$route_at and $block_exists) or ($sing and $proxy.network=="tcp") then "阻断，仅使用 TCP"
 else "允许（尚未验证 SOCKS 的 UDP 可用性）" end),
(if $sing then [{address:$proxy.server,port:$proxy.server_port,users:
   (if ($proxy.username // "")=="" and ($proxy.password // "")=="" then [] else [{user:$proxy.username,pass:$proxy.password}] end)}]
 else ($proxy.settings.servers // []) end) as $servers |
if ($servers|length)==0 then "  SOCKS 服务器地址未配置。" else
$servers[] | "  SOCKS 地址：\(.address|text)", "  端口：\(.port|text)",
(if ((.users // [])|length)==0 then "  认证：无账号 / IP 白名单" else
 .users[] | "  用户名：\(.user|text)", "  密码：" + (if (.pass // "")=="" then "未设置" else "******（已设置）" end) end)
end end end end
JQ
}
show_status() {
    local state
    state=$(service_state) || return 1
    say "主配置：$CONFIG_PATH"
    say "服务：$(printf '%s\n' "$state" | property ActiveState) / $(printf '%s\n' "$state" | property SubState)"
    jq -r '.Nodes[]|"节点 ID \(.NodeID) · \(.NodeType) · 内核 \(.Core)"' "$CONFIG_PATH"
    [[ $(printf '%s\n' "$state" | property SubState) == running ]] || diagnosis
}
configure_menu() {
    local count index answer
    pending_check || return 1
    count=$(jq '.Nodes|length' "$CONFIG_PATH") || return 1
    jq -r '.Nodes|to_entries[]|"\(.key+1). 节点 ID \(.value.NodeID) · \(.value.NodeType) · \(.value.Core)"' "$CONFIG_PATH"
    if [[ $count == 1 ]]; then ask '选择节点前面的序号' 1; else ask '选择节点前面的序号'; fi || return 1
    [[ $REPLY =~ ^[1-9][0-9]*$ && ${#REPLY} -le 4 ]] || { fail '请输入节点前面的数字序号。'; return 1; }
    index=$((10#$REPLY-1)); ((index<count)) || return 1
    say '正在检查当前 V2bX 服务……'
    healthy 5 || { diagnosis; say '可先用菜单 2 单独测试 SOCKS。'; return 1; }
    ask_endpoint || return 1
    say 'SOCKS 是否明确支持 UDP？'
    say '1. 不支持 / 不确定：只代理 TCP，阻断 UDP'
    say '2. 支持：TCP 和 UDP 都经 SOCKS'
    ask '请选择' 1 || return 1; answer=$REPLY
    [[ $answer == 1 || $answer == 2 ]] || return 1
    jq --arg value "$answer" '.udp=($value=="2")' "$TASK_DIR/endpoint.json" > "$TASK_DIR/endpoint.next" && mv "$TASK_DIR/endpoint.next" "$TASK_DIR/endpoint.json" || return 1
    build_candidate "$index" "$TASK_DIR/endpoint.json" || return 1
    say "即将配置：$(jq -r '.kind+" / 节点 "+(.node.NodeID|tostring)' "$TASK_DIR/selection.json")"
    jq -r '"SOCKS 接入：\(.host):\(.port)；认证："+(if .username=="" then "无账号 / IP 白名单" else "账号密码（不显示）" end)' "$TASK_DIR/endpoint.json"
    say '仅改变所选节点出口；保留拦截规则。生效时整个 V2bX 服务会短暂重启。'
    say '普通 SOCKS 不加密；如服务商提供加密隧道，请通过隧道接入。'
    confirm '确认备份、保存并生效' || { say '已取消，未修改配置。'; return 0; }
    healthy 0 || { fail '现有服务状态已变化，请先检查。'; return 1; }
    say '正在提交后台任务，提交成功后 SSH 断开也会继续执行……'
    submit_job apply
}

remove_menu() {
    local count index
    pending_check || return 1
    count=$(jq -er '.Nodes | if type=="array" then length else error("nodes") end' "$CONFIG_PATH") || return 1
    [[ $count != 0 ]] || { say '暂无节点。'; return 0; }
    jq -r '.Nodes|to_entries[]|"\(.key+1). 节点 ID \(.value.NodeID) · \(.value.NodeType) · \(.value.Core)"' "$CONFIG_PATH" || return 1
    if [[ $count == 1 ]]; then ask '选择要删除 SOCKS 出口的节点序号' 1
    else ask '选择要删除 SOCKS 出口的节点序号'; fi || return 1
    [[ $REPLY =~ ^[1-9][0-9]*$ && ${#REPLY} -le 4 ]] || { fail '请输入节点前面的数字序号。'; return 1; }
    index=$((10#$REPLY-1)); ((index<count)) || return 1
    build_remove_candidate "$index" || return 1
    say "即将删除 SOCKS 出口：$(jq -r '.kind+" / 节点 "+(.node.NodeID|tostring)' "$TASK_DIR/selection.json")"
    say '保留节点本身，清理此节点的助手 SOCKS 出站、路由及 UDP 阻断规则。'
    say '恢复原有默认路由（通常为 VPS 直连），出口 IP 可能改变；其他节点与自定义分流保留。'
    say '无需测试已过期 SOCKS；生效时整个 V2bX 服务会短暂重启，失败自动恢复删除前配置。'
    confirm '确认备份、删除并生效' || { say '已取消，未修改配置。'; return 0; }
    submit_job remove
}

# systemd owns the worker, so disconnecting the terminal cannot cancel the transaction.
prepare_job() {
    local action=$1 root=${CONFIG_PATH%/*}/socks-helper-jobs unit files
    JOB_DIR=''
    [[ $action == apply || $action == remove || $action == restore ]] || return 1
    [[ ! -L $root ]] || return 1
    mkdir -p "$root" && chmod 700 "$root" || return 1
    JOB_DIR=$(mktemp -d "$root/job-$(date +%Y%m%d-%H%M%S)-XXXXXX") || return 1
    chmod 700 "$JOB_DIR" || return 1
    mkdir -m 700 "$JOB_DIR/v2bx-socks.work" || return 1
    cp -R "$TASK_DIR/." "$JOB_DIR/v2bx-socks.work/" || return 1
    cp "$SELF_PATH" "$JOB_DIR/v2bx-socks.work/helper.sh" || return 1
    chmod 600 "$JOB_DIR/v2bx-socks.work/helper.sh" || return 1
    unit="v2bx-socks-${JOB_DIR##*/}"
    files=$(printf '%s\n' "${FILES[@]}" | jq -Rsc 'split("\n")|map(select(length>0))') || return 1
    jq -n --arg action "$action" --arg config "$CONFIG_PATH" --arg sha "$(hash_file "$CONFIG_PATH")" \
        --arg work "$WORK_DIR" --arg backup "$BACKUP_ROOT" --arg tx "$TX_DIR" \
        --arg candidate_sha "${CONFIG_SHA:-}" --arg unit "$unit" --argjson files "$files" \
        '{action:$action,config:$config,sha:$sha,work:$work,backup:$backup,transaction:$tx,
          candidate_sha:$candidate_sha,unit:$unit,files:$files}' > "$JOB_DIR/job.json" || return 1
    chmod 600 "$JOB_DIR/job.json"
}
job_result() {
    jq -n --arg status "$1" --argjson code "$2" '{status:$status,exit_code:$code}' > "$JOB_DIR/result.next" &&
        atomic_copy "$JOB_DIR/result.next" "$JOB_DIR/result.json"
}
job_active() {
    local unit state
    unit=$(jq -er '.unit' "$1/job.json" 2>/dev/null) || return 1
    [[ $unit =~ ^v2bx-socks-job-[A-Za-z0-9-]+$ ]] || return 1
    # systemd 219 (CentOS 7) has no --value; parse the Property=value form instead.
    state=$(systemctl show "$unit.service" --property=ActiveState 2>/dev/null) || return 1
    state=${state#ActiveState=}
    [[ $state == active || $state == activating || $state == deactivating ]]
}
show_job() {
    local dir=$1 status
    say "后台任务：${dir##*/}"
    if [[ -f $dir/result.json ]]; then
        status=$(jq -r '.status' "$dir/result.json")
        if [[ $status == succeeded ]]; then say '结果：已完成。'; else say '结果：未成功，请检查下面的结果及服务状态。'; fi
        [[ ! -f $dir/output.log ]] || cat "$dir/output.log"
    elif job_active "$dir"; then
        say '结果：正在后台处理。SSH 断开不影响任务，请稍后运行 v2bx-socks --last-job。'
    else
        say '结果：未确认完成，任务可能未启动或被中断。请查看服务状态；如有未完成备份，用菜单 5 恢复。'
    fi
}
show_last_job() {
    local dir latest='' root=${CONFIG_PATH%/*}/socks-helper-jobs
    for dir in "$root"/job-*; do [[ ! -f $dir/job.json ]] || latest=$dir; done
    if [[ -n $latest ]]; then show_job "$latest"; else say '暂无后台任务记录。'; fi
}
check_running_jobs() {
    local dir root=${CONFIG_PATH%/*}/socks-helper-jobs
    for dir in "$root"/job-*; do
        [[ -f $dir/job.json && ! -f $dir/result.json ]] || continue
        if job_active "$dir"; then show_job "$dir"; return 1; fi
    done
}
systemd_major() {
    local line=''
    IFS= read -r line < <(systemd-run --version 2>/dev/null) || true
    [[ $line =~ ^systemd\ ([0-9]+) ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}
# Usage: launch_unit UNIT MAX_SECONDS STOP_SECONDS LOG COMMAND...
# Type=exec needs systemd 240. CentOS 7 ships 219 (some builds backport --collect)
# and has no RuntimeMaxSec, so older systemd limits the worker with timeout(1).
# --pipe/--pty/--scope would tie execution to the SSH client. Do not use them.
launch_unit() {
    local unit=$1 max=$2 stop=$3 log=$4 major help limiter
    shift 4
    local -a args=(--quiet --unit="$unit" --property=TimeoutStopSec="$stop")
    help=$(systemd-run --help 2>&1) || true
    [[ $help != *--collect* ]] || args+=(--collect)
    major=$(systemd_major) || major=0
    if ((major >= 240)); then
        args+=(--property=Type=exec --property=RuntimeMaxSec="$max")
    else
        limiter=$(command -v timeout) || {
            printf '缺少 timeout 命令，无法在 systemd %s 上限制后台任务时长。\n' "${major/#0/未知版本}" > "$log"
            return 1
        }
        args+=(--property=Type=simple)
        set -- "$limiter" --signal=TERM --kill-after="$stop" "$max" "$@"
    fi
    systemd-run "${args[@]}" "$@" > "$log" 2>&1
}
show_launch_log() {
    ui_line 33 "启动日志：$1" >&2
    [[ ! -s $1 ]] || tail -n 20 "$1" | sed 's/^/  /' >&2
}
submit_job() {
    local action=$1 unit
    command -v systemd-run >/dev/null 2>&1 || { fail '缺少 systemd-run，未修改配置。'; return 1; }
    if ! prepare_job "$action"; then
        [[ -z $JOB_DIR ]] || rm -rf "$JOB_DIR/v2bx-socks.work"
        fail '无法准备后台任务，未修改配置。'; return 1
    fi
    unit=$(jq -er '.unit' "$JOB_DIR/job.json") || return 1
    if ! launch_unit "$unit" 180 60 "$JOB_DIR/launch.log" \
        /bin/bash "$JOB_DIR/v2bx-socks.work/helper.sh" --worker "$JOB_DIR"; then
        # A lost reply does not imply that systemd rejected the start request.
        if ! job_active "$JOB_DIR" && [[ ! -f $JOB_DIR/result.json ]]; then
            job_result failed 1 || true
            rm -rf "$JOB_DIR/v2bx-socks.work"
            show_launch_log "$JOB_DIR/launch.log"
            fail '后台任务启动失败，未修改配置。'; return 1
        fi
    fi
    BACKGROUND_SUBMITTED=true
    TX_ARMED=false; TX_DIR=''
    exec 8>&-
    say '已交给后台处理；SSH 断开后无需重复填写，重新登录可查看结果。'
    say '查询命令：v2bx-socks --last-job'
}
wait_job() {
    local i
    for ((i=0;i<100;i++)); do
        if [[ -f $JOB_DIR/result.json ]]; then show_job "$JOB_DIR"; return 0; fi
        sleep 1
    done
    show_job "$JOB_DIR"
}
job_cleanup() {
    local code=$?
    trap - EXIT
    trap '' INT TERM HUP
    if [[ $TX_ARMED == true && -n $TX_DIR ]]; then rollback || code=1; fi
    job_result "$([[ $code == 0 ]] && printf succeeded || printf failed)" "$code" || true
    (exit "$code")
    cleanup
}
job_worker() {
    local state action file expected actual_config interrupted=false
    JOB_DIR=$1
    # Only root-private job bundles produced by this helper can supply worker input.
    [[ -d $JOB_DIR && ! -L $JOB_DIR && -O $JOB_DIR ]] || return 1
    [[ $(metadata "$JOB_DIR" | cut -d ' ' -f 1) == 700 ]] || return 1
    safe_path "$JOB_DIR/job.json" && valid_json "$JOB_DIR/job.json" || return 1
    umask 077
    exec > "$JOB_DIR/output.log" 2>&1
    TASK_DIR="$JOB_DIR/v2bx-socks.work"
    [[ -d $TASK_DIR && ! -L $TASK_DIR ]] || return 1
    trap job_cleanup EXIT
    trap 'exit 143' TERM HUP
    trap 'exit 130' INT
    state="$JOB_DIR/job.json"
    CONFIG_PATH=$(jq -er '.config' "$state") || return 1
    safe_path "$CONFIG_PATH" || return 1
    [[ ${JOB_DIR%/*} == "${CONFIG_PATH%/*}/socks-helper-jobs" ]] || return 1
    [[ ! -L ${CONFIG_PATH%/*}/.v2bx-socks.lock ]] || return 1
    exec 8>"${CONFIG_PATH%/*}/.v2bx-socks.lock" || return 1
    flock -w 20 8 || { fail '无法取得配置锁，未应用配置。'; return 1; }
    expected=$(jq -er '.sha' "$state") || return 1
    [[ $(hash_file "$CONFIG_PATH") == "$expected" ]] || { fail '主配置在提交后发生变化，未应用配置。'; return 1; }
    actual_config=$CONFIG_PATH
    discover || return 1
    [[ $CONFIG_PATH == "$actual_config" ]] || { fail '服务配置路径发生变化，未应用配置。'; return 1; }
    CONFIG_SHA=$(jq -r '.candidate_sha' "$state") || return 1
    FILES=()
    while IFS= read -r file; do FILES+=("$file"); done < <(jq -r '.files[]' "$state")
    action=$(jq -er '.action' "$state") || return 1
    case $action in
        apply) pending_check && healthy 0 && apply_candidate ;;
        remove) pending_check && apply_candidate remove ;;
        restore)
            TX_DIR=$(jq -er '.transaction' "$state") || return 1
            [[ ${TX_DIR%/*} == "$BACKUP_ROOT" ]] || return 1
            [[ $(jq -r '.status' "$TX_DIR/manifest.json") == applied ]] || interrupted=true
            restore_check "$interrupted" && restore_candidate "$interrupted"
            ;;
        *) fail '未知后台任务动作。'; return 1 ;;
    esac
}

update_fetch() {
    curl -q --fail --location --silent --show-error --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 45 --retry 1 --output "$2" "$1"
}
valid_version() { [[ $1 =~ ^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$ ]]; }
compare_versions() {
    local i a b left=() right=()
    valid_version "$1" && valid_version "$2" || return 1
    IFS=. read -r -a left <<< "$1"
    IFS=. read -r -a right <<< "$2"
    for ((i=0;i<3;i++)); do
        a=$((10#${left[$i]})); b=$((10#${right[$i]}))
        if ((a>b)); then say 1; return 0; fi
        if ((a<b)); then say -1; return 0; fi
    done
    say 0
}
update_helper() {
    local current_sha commit base expected actual latest comparison backup mode file_uid file_gid disk_version
    RELOAD_HELPER=false
    [[ -d $TASK_DIR && -f $SELF_PATH && ! -L $SELF_PATH ]] || {
        fail '请先将助手安装或保存为普通脚本文件，再从菜单更新。'; return 1;
    }
    if [[ $TX_ARMED == true && -n $TX_DIR ]]; then
        fail '存在未完成的配置操作，请先恢复后再更新助手。'; return 1
    fi
    disk_version=$(sed -n 's/^VERSION=//p' "$SELF_PATH")
    [[ $disk_version == "$VERSION" ]] || { fail '助手文件已被其他操作修改，请退出菜单后重新运行。'; return 1; }
    current_sha=$(hash_file "$SELF_PATH") || return 1
    say "当前版本：$VERSION"
    say '正在检查 GitHub 上的助手更新……'
    if ! update_fetch 'https://api.github.com/repos/joyefrck/v2bx_Outbound/git/ref/heads/main' "$TASK_DIR/update-head.json"; then
        fail '无法检查更新，请检查 GitHub 连接或稍后重试。当前助手保持不变。'; return 1
    fi
    commit=$(jq -er '.object.sha | select(type=="string" and test("^[0-9a-f]{40}$"))' "$TASK_DIR/update-head.json" 2>/dev/null) || {
        fail 'GitHub 返回的版本信息无效，当前助手保持不变。'; return 1;
    }
    # Fetch both artifacts from one immutable commit, avoiding inconsistent branch caches.
    base="https://raw.githubusercontent.com/joyefrck/v2bx_Outbound/$commit"
    if ! update_fetch "$base/v2bx-socks.sh" "$TASK_DIR/update-script" ||
       ! update_fetch "$base/SHA256SUMS" "$TASK_DIR/update-checksums"; then
        fail '下载失败，当前助手保持不变。'; return 1
    fi
    expected=$(awk '$2=="v2bx-socks.sh" && NF==2 {print $1}' "$TASK_DIR/update-checksums") || return 1
    actual=$(hash_file "$TASK_DIR/update-script") || return 1
    [[ $expected =~ ^[0-9a-f]{64}$ && $expected == "$actual" ]] || {
        fail '更新文件校验失败，当前助手保持不变。'; return 1;
    }
    bash -n "$TASK_DIR/update-script" 2>/dev/null || { fail '更新文件语法检查失败，当前助手保持不变。'; return 1; }
    head -n 2 "$TASK_DIR/update-script" | grep -Fq '# V2bX SOCKS Helper ' || { fail '下载内容不是本助手。'; return 1; }
    # Parse the literal version; do not run downloaded code before confirmation.
    latest=$(sed -n 's/^VERSION=//p' "$TASK_DIR/update-script")
    valid_version "$latest" || { fail '更新文件的版本号格式无效。'; return 1; }
    comparison=$(compare_versions "$latest" "$VERSION") || return 1
    say "仓库版本：$latest"
    if [[ $comparison == -1 ]]; then say '仓库版本低于当前版本，保持当前版本，不降级。'; return 0; fi
    if [[ $comparison == 0 && $current_sha == "$actual" ]]; then
        say "当前已是最新版本（${VERSION}）。"; return 0
    fi
    [[ $comparison != 0 ]] || say '版本号相同，但文件内容有更新。'
    say '更新前备份助手文件，保留现有 SOCKS 配置和备份；更新完成后重新打开菜单。'
    confirm '更新助手' || { say '已取消更新。'; return 0; }
    [[ $(hash_file "$SELF_PATH") == "$current_sha" ]] || { fail '助手文件已被其他操作修改，请重新运行后再检查更新。'; return 1; }
    read -r mode file_uid file_gid < <(metadata "$SELF_PATH")
    [[ $mode =~ ^[0-7]+$ && $file_uid =~ ^[0-9]+$ && $file_gid =~ ^[0-9]+$ ]] || return 1
    backup="$SELF_PATH.bak-$VERSION-${current_sha:0:12}"
    if [[ -e $backup || -L $backup ]]; then
        [[ $(hash_file "$backup") == "$current_sha" ]] || { fail '助手备份文件冲突，未更新。'; return 1; }
    else
        atomic_copy "$SELF_PATH" "$backup" "$mode" "$file_uid:$file_gid" || { fail '无法备份当前助手，未更新。'; return 1; }
    fi
    [[ $(hash_file "$SELF_PATH") == "$current_sha" ]] || { fail '助手文件已被其他操作修改，未覆盖。'; return 1; }
    if ! atomic_copy "$TASK_DIR/update-script" "$SELF_PATH" "$mode" "$file_uid:$file_gid"; then
        if [[ $(hash_file "$SELF_PATH") == "$actual" ]]; then
            atomic_copy "$backup" "$SELF_PATH" "$mode" "$file_uid:$file_gid" || true
        fi
        fail "写入更新未完成，原助手备份：$backup"; return 1
    fi
    [[ $(hash_file "$SELF_PATH") == "$actual" ]] || { fail "更新后校验失败，原助手备份：$backup"; return 1; }
    say "已更新到 ${latest}。原助手备份：$backup"
    RELOAD_HELPER=true
}

cleanup() {
    local code=$?
    trap - EXIT
    trap '' INT TERM HUP
    if [[ $TX_ARMED == true && -n $TX_DIR ]]; then rollback || true; fi
    [[ -z $ATOMIC_TMP ]] || rm -f "$ATOMIC_TMP"
    if [[ -n $TASK_DIR && $TASK_DIR == */v2bx-socks.* && -d $TASK_DIR ]]; then rm -rf "$TASK_DIR"; fi
    if [[ $code == 0 && $RELOAD_HELPER == true ]]; then
        say '正在重新打开新版菜单……'
        exec 8>&- 9>&-
        trap - INT TERM HUP
        exec bash "$SELF_PATH"
    fi
    exit "$code"
}
help_text() {
    cat <<'HELP'
V2bX 中文 SOCKS 出口助手 2.8（轻量版）
安装后使用：v2bx-socks
只读查看：v2bx-socks --status
查看 SOCKS 配置：v2bx-socks --show-socks（密码隐藏）
手动上传脚本后使用：bash v2bx-socks.sh
依赖：Bash、jq、curl，以及 Linux 自带的 systemd/coreutils 工具。
独立 Hysteria2 还需要内核提供 hy2-config-json 命令；旧内核会在写入前停止并提示更新。
菜单：按节点配置 SOCKS、只测试出口、恢复备份、查看状态、查看 SOCKS 配置、检查 / 更新助手、删除节点 SOCKS 出口。
菜单 7 删除所选节点的助手 SOCKS 配置，恢复原有默认路由；不删除节点。
菜单 6 可检查 GitHub 更新，确认后备份并更新助手，不重启 V2bX。
确认保存后由独立后台任务应用；SSH 断开后仍继续执行。
查看最近任务：v2bx-socks --last-job；生效时短暂重启整个 V2bX 服务。
无需 Python，不会安装、升级或重装 V2bX。
HELP
}
helper_menu() {
    local choice
    while true; do
        show_menu
        ask '请选择 [1-8]' 8 || return 1; choice=$REPLY
        case $choice in
            8) return 0;; 7) remove_menu || true;; 1) configure_menu || true;; 2) ask_endpoint || true;;
            5) restore_menu || true;; 4) show_status || true;; 3) show_socks_config || true;;
            6) if update_helper && [[ $RELOAD_HELPER == true ]]; then return 0; fi;;
            *) say '请输入菜单中的数字。';;
        esac
        if [[ $BACKGROUND_SUBMITTED == true ]]; then wait_job; return 0; fi
    done
}

main() {
    local item missing=() choice
    if [[ ${1:-} == --worker && $# == 2 ]]; then [[ $EUID == 0 ]] || return 1; job_worker "$2"; return $?; fi
    case ${1:-} in --help|-h) help_text; return 0;; --version) say "$VERSION"; return 0;; ''|--status|--show-socks|--last-job) ;; *) help_text; return 1;; esac
    [[ $EUID == 0 ]] || { fail '请使用 root 用户运行。'; return 1; }
    for item in systemctl ss flock sha256sum stat sync; do command -v "$item" >/dev/null 2>&1 || { fail "缺少系统工具：$item"; return 1; }; done
    for item in jq curl; do command -v "$item" >/dev/null 2>&1 || missing+=("$item"); done
    if [[ ${#missing[@]} -gt 0 ]]; then
        [[ $# == 0 ]] || { fail '缺少 jq 或 curl，请不带参数运行，按提示安装。'; return 1; }
        exec 9<>/dev/tty || return 1
        say "缺少工具：${missing[*]}"
        confirm '安装这些轻量工具' || return 0
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update && apt-get install -y --no-install-recommends "${missing[@]}" ca-certificates || return 1
        elif command -v dnf >/dev/null 2>&1; then dnf install -y "${missing[@]}" ca-certificates || return 1
        elif command -v yum >/dev/null 2>&1; then yum install -y "${missing[@]}" ca-certificates || return 1
        else fail '请先安装 jq 和 curl。'; return 1; fi
    fi
    discover || return 1
    if [[ ${1:-} == --last-job ]]; then show_last_job; return $?; fi
    if [[ ${1:-} == --status ]]; then show_status; return $?; fi
    if [[ ${1:-} == --show-socks ]]; then show_socks_config; return $?; fi
    SELF_PATH="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
    umask 077
    TASK_DIR=$(mktemp -d /tmp/v2bx-socks.XXXXXX) || return 1
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    exec 9<>/dev/tty || { fail '请通过交互 SSH 终端运行。'; return 1; }
    show_last_job
    check_running_jobs || return 1
    [[ ! -L ${CONFIG_PATH%/*}/.v2bx-socks.lock ]] || return 1
    exec 8>"${CONFIG_PATH%/*}/.v2bx-socks.lock" || return 1
    flock -n 8 || { fail '另一个出口助手正在运行，请先关闭它。'; return 1; }
    check_running_jobs || return 1
    helper_menu
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
