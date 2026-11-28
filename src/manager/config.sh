# Shared node wizard, adapted from upstream initconfig.sh (MPL-2.0).
m_panel() {
    local existing=${1:-} profiles="$candidate/panels.json" count choice
    m_section '面板连接'
    if [[ -n $existing ]]; then
        # Keep each address/key pair together and preserve first-seen order.
        # The candidate directory is private; credentials never enter argv/output.
        jq '[.Nodes[] | select((.ApiHost|type)=="string" and (.ApiKey|type)=="string") |
          select((.ApiHost|test("^https?://[^\\s]+$")) and
                 (.ApiKey|length)>0 and (.ApiKey|test("[\\r\\n]")|not))] |
          reduce .[] as $n ([];
            if any(.[]; .ApiHost==$n.ApiHost and .ApiKey==$n.ApiKey) then .
            else .+[$n|{ApiHost,ApiKey,NodeID}] end)' "$existing" > "$profiles" || return 1
        count=$(jq length "$profiles") || return 1
        if ((count>0)); then
            m_line 37 '  已读取现有节点的面板配置，回车复用第 1 套地址与 API Key。'
            jq -r 'to_entries[]|"  \(.key+1). 面板：\(.value.ApiHost|@json) | 来源节点 ID：\(.value.NodeID|@json)"' "$profiles"
            m_option 0 '手动填写其他面板地址与 API Key'
            m_ask "请选择面板配置 [0-${count}]（回车 1）" || return 1
            choice=${M_REPLY:-1}
            if [[ $choice != 0 ]]; then
                [[ $choice =~ ^[1-9][0-9]{0,5}$ ]] && ((choice<=count)) || {
                    m_error '面板配置序号无效。'; return 1;
                }
                api_host=$(jq -r --argjson i "$((choice-1))" '.[$i].ApiHost' "$profiles") || return 1
                api_key=$(jq -r --argjson i "$((choice-1))" '.[$i].ApiKey' "$profiles") || return 1
                M_REPLY=''
                m_line 32 '  ✓ 已复用所选面板地址与 API Key。'
                return 0
            fi
        fi
    fi
    m_ask '请输入面板网址（https://example.com）' || return 1
    [[ $M_REPLY =~ ^https?://[^[:space:]]+$ ]] || { m_error '面板地址须以 http:// 或 https:// 开头。'; return 1; }
    api_host=$M_REPLY
    m_secret '请输入面板对接 API Key（直接显示）' || return 1
    [[ -n $M_REPLY ]] || return 1
    api_key=$M_REPLY; M_REPLY=''
}
m_node() {
    local core node_ids protocol reality=n tls=n certmode=none domain=example.com fast=true listen=0.0.0.0 certfile keyfile provider='' dnsenv='{}'
    if [[ -n ${M_NODE_CORE:-} ]]; then core=$M_NODE_CORE
    else
        m_choose '节点核心' '请选择节点核心 [1-3]' 'Xray' 'sing-box' '独立 Hysteria2' || return 1
        case $M_REPLY in 1) core=xray;; 2) core=sing;; 3) core=hysteria2;; *) m_error '请选择 1、2 或 3。'; return 1;; esac
    fi
    m_line 37 '  单个节点填一个 ID；批量填写如 101,102,103（也支持空格、中文逗号）。'
    m_line 37 '  同组节点共用面板、内核、协议和证书配置，只有 ID 不同。'
    m_ask '请输入节点 Node ID（一个或多个正整数）' || return 1
    node_ids=$(printf '%s' "$M_REPLY" | jq -Rsc '
      gsub("，"; ",") |
      if test("^[ \\t]*[1-9][0-9]{0,9}([ \\t]*,[ \\t]*[1-9][0-9]{0,9}|[ \\t]+[1-9][0-9]{0,9})*[ \\t]*$")
      then [scan("[0-9]+") | tonumber] else error("invalid node IDs") end |
      if length == (unique | length) then . else error("duplicate node IDs") end
    ' 2>/dev/null) || { m_error 'Node ID 须为 1 至 10 位正整数，用逗号或空格分隔；不能重复、留空项或填写范围。'; return 1; }
    if [[ $core == hysteria2 ]]; then protocol=hysteria2
    else
        m_protocol_options '请选择协议 [1-8]' || return 1
        case $M_REPLY in 1) protocol=shadowsocks;; 2) protocol=vless;; 3) protocol=vmess;; 4) protocol=hysteria;; 5) protocol=hysteria2;; 6) protocol=trojan;; 7) protocol=tuic;; 8) protocol=anytls;; *) return 1;; esac
        if [[ $core == xray && $protocol != shadowsocks && $protocol != vless && $protocol != vmess && $protocol != trojan ]]; then
            m_error '此协议请使用 sing-box 或独立 Hysteria2 内核。'; return 1
        fi
    fi
    if [[ $protocol == vless ]]; then m_ask '是否为 Reality 节点？[y/N]' || return 1; reality=$M_REPLY; fi
    case $protocol in hysteria|hysteria2|tuic|anytls) tls=y; fast=false;; esac
    if [[ $reality != [yY] && $tls != y ]]; then m_ask '是否配置 TLS？[y/N]' || return 1; tls=$M_REPLY; fi
    certfile="$M_CONFIG/fullchain.cer"; keyfile="$M_CONFIG/cert.key"
    if [[ $reality != [yY] && $tls == [yY] ]]; then
        m_choose 'TLS 证书' '请选择证书模式 [1-4]' 'HTTP 自动申请' 'DNS 自动申请' '已有证书（file）' '自签证书（self）' || return 1
        case $M_REPLY in 1) certmode=http;; 2) certmode=dns;; 3) certmode=file;; 4) certmode=self;; *) return 1;; esac
        m_ask '请输入证书域名' || return 1; domain=$M_REPLY
        [[ -n $domain ]] || return 1
        if [[ $certmode == file ]]; then
            m_ask '证书文件绝对路径' || return 1; certfile=$M_REPLY
            m_ask '私钥文件绝对路径' || return 1; keyfile=$M_REPLY
            [[ $certfile == /* && $keyfile == /* && -f $certfile && -f $keyfile ]] || { m_error '证书和私钥文件必须存在。'; return 1; }
        elif [[ $certmode == dns ]]; then
            m_ask 'DNS Provider（例如 cloudflare）' || return 1; provider=$M_REPLY
            m_secret 'DNS 环境参数 JSON（例如 {"CF_DNS_API_TOKEN":"…"}，直接显示）' || return 1
            dnsenv=$M_REPLY; M_REPLY=''
            printf '%s' "$dnsenv" | jq -e 'type=="object" and all(.[]; type=="string")' >/dev/null 2>&1 || return 1
        fi
    fi
    [[ $core != sing || $(check_ipv6_support) != 1 ]] || listen=::
    # All strings, including secrets, enter jq through stdin, never process arguments.
    printf '%s\n' "$core" "$api_host" "$api_key" "$node_ids" "$protocol" "$certmode" "$domain" "$listen" "$fast" "$certfile" "$keyfile" "$provider" "$dnsenv" "$M_CONFIG" |
        jq -Rsc 'split("\n") as $v |
        {Core:$v[0],ApiHost:$v[1],ApiKey:$v[2],NodeType:$v[4],Timeout:30,
         ListenIP:$v[7],SendIP:"0.0.0.0",DeviceOnlineMinTraffic:200,MinReportTraffic:0,
         CertConfig:{CertMode:$v[5],RejectUnknownSni:false,CertDomain:$v[6],CertFile:$v[9],KeyFile:$v[10],
            Email:"v2bx@github.com",Provider:$v[11],DNSEnv:($v[12]|fromjson)}} |
        if .Core=="xray" then .+{EnableProxyProtocol:false,EnableUot:true,EnableTFO:true,EnableDNS:true,DNSType:"ForceIPv4"}
        elif .Core=="sing" then .+{TCPFastOpen:($v[8]=="true"),SniffEnabled:true}
        else .+{ListenIP:"",Hysteria2ConfigPath:($v[13]+"/hy2config.yaml")} end |
        ($v[3]|fromjson)[] as $id | .NodeID=$id' >> "$candidate/nodes.jsonl" || return 1
    m_line 32 "  ✓ 节点已填写 · ID ${node_ids} · ${core} / ${protocol}"
}
m_collect_nodes() {
    local candidate=$1 existing=${2:-} api_host='' api_key='' fixed=n node_number=1
    m_panel "$existing" || return 1
    if [[ -n $existing ]]; then
        m_ask '后续节点是否共用面板地址与 API Key？[Y/n]' || return 1; fixed=${M_REPLY:-y}
    else
        m_ask '后续节点是否共用面板地址与 API Key？[y/N]' || return 1; fixed=$M_REPLY
    fi
    while true; do
        m_section "第 ${node_number} 组节点（可填单个或多个 ID）"
        m_node || return 1
        m_ask '是否继续添加节点？[y/N]' || return 1
        [[ $M_REPLY == [yY] ]] || break
        node_number=$((node_number+1))
        [[ $fixed == [yY] ]] || m_panel "$existing" || return 1
    done
    api_key=''; M_REPLY=''
    jq -se '[.[] | [.ApiHost, (.NodeType|ascii_downcase), .NodeID]] |
      length == (unique|length)' "$candidate/nodes.jsonl" >/dev/null || {
        m_error '同一面板、协议下的节点 ID 重复；未保存。'; return 1;
    }
}
m_core_filter() {
    cat <<'JQ'
# V2bX's built-in Xray policy closes connections after 30 s without traffic; Xray uses 300 s.
# Keep V2bX's other values so only the idle timeout changes.
def xray_connection: {handshake:4,connIdle:300,uplinkOnly:2,downlinkOnly:4,bufferSize:64};
def xray_idle_missing: .Type=="xray" and ((.XrayConnectionConfig|type)!="object" or (.XrayConnectionConfig|has("connIdle")|not));
def core_config($root):
    if .=="xray" then {Type:.,Log:{Level:"error",ErrorPath:($root+"/error.log")},
      DnsConfigPath:($root+"/dns.json"),OutboundConfigPath:($root+"/custom_outbound.json"),RouteConfigPath:($root+"/route.json"),
      XrayConnectionConfig:xray_connection}
    elif .=="sing" then {Type:.,Log:{Level:"error",Timestamp:true},
      NTP:{Enable:false,Server:"time.apple.com",ServerPort:0},OriginalPath:($root+"/sing_origin.json")}
    else {Type:.,Log:{Level:"error"}} end;
JQ
}
m_build_config() {
    local candidate=$1
    m_collect_nodes "$candidate" || return 1
    { m_core_filter; printf '%s\n' '{Log:{Level:"error",Output:""},Nodes:.,Cores:([.[].Core]|unique|map(core_config($root)))}'; } > "$candidate/cores.jq" || return 1
    jq -s --arg root "$M_CONFIG" -f "$candidate/cores.jq" "$candidate/nodes.jsonl" > "$candidate/config.json" || return 1
    rm "$candidate/cores.jq"
    rm "$candidate/nodes.jsonl"
    write_route_templates "$candidate"
}
m_xray_idle_pending() {
    [[ -f $M_CONFIG/config.json && ! -L $M_CONFIG/config.json ]] || return 1
    jq -e "$(m_core_filter) any(.Cores[]?; xray_idle_missing)" "$M_CONFIG/config.json" >/dev/null 2>&1
}
# Existing installs keep V2bX's 30 s idle default until their Xray cores name connIdle.
# Values the administrator already set are kept; only absent connIdle becomes 300.
m_xray_idle_migrate() (
    umask 077
    m_need_install && m_lock && m_standard_config || exit 1
    m_xray_idle_pending || { m_line 37 '  Xray 空闲超时已配置，无需修改。'; exit 0; }
    stage=''; backup=''; armed=false; was_active=false; count=0; before=''
    M_FILES=(config.json)
    stage=$(mktemp -d "$M_CONFIG/.manager-idle.XXXXXX") || exit 1
    m_idle_cleanup() {
        local code=$?
        trap - EXIT; trap '' HUP INT TERM
        if [[ $armed == true ]]; then
            if systemctl stop V2bX && m_restore_files "$backup"; then
                if [[ $was_active == true ]]; then systemctl start V2bX || true; fi
                printf '空闲超时修改未完成，已恢复原配置。备份：%s\n' "$backup"
            else printf '恢复不完整，请保持服务停止并检查备份：%s\n' "$backup" >&2; fi
            code=1
        fi
        rm -rf "$stage"
        exit "$code"
    }
    trap m_idle_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    before=$(m_core_file_hash "$M_CONFIG/config.json")
    { m_core_filter; printf '%s\n' '.Cores |= map(if xray_idle_missing then
        .XrayConnectionConfig = (xray_connection + (if (.XrayConnectionConfig|type)=="object" then .XrayConnectionConfig else {} end) + {connIdle:300})
        else . end)'; } > "$stage/idle.jq" || exit 1
    jq -f "$stage/idle.jq" "$M_CONFIG/config.json" > "$stage/config.json" || exit 1
    jq -e --slurpfile old "$M_CONFIG/config.json" \
        '($old[0]|del(.Cores[]?.XrayConnectionConfig)) == del(.Cores[]?.XrayConnectionConfig)' "$stage/config.json" >/dev/null || {
        m_error '无法安全生成新配置，未修改。'; exit 1;
    }
    count=$(jq "$(m_core_filter) [.Cores[]?|select(xray_idle_missing)]|length" "$M_CONFIG/config.json") || exit 1
    m_section 'Xray 长连接空闲超时'
    m_line 33 "  ! ${count} 个 Xray 内核仍使用 V2bX 默认的 30 秒空闲超时（Xray 原生为 300 秒）。"
    m_line 37 '  连接 30 秒没有数据就会被断开，空闲的 SSH、推送、游戏等长连接会被提前切断。'
    m_line 37 '  将 connIdle 改为 300 秒，其余超时及缓冲保持原值；已手动设置的值不变。'
    m_line 37 '  需要重启整个 V2bX 服务，现有连接会短暂中断；失败自动恢复原配置。'
    m_confirm '现在修改并重启 V2bX？' || {
        : > "$M_CONFIG/.xray-idle-skipped"
        m_line 37 '  已跳过，菜单不再提醒；之后可运行 v2bx xray-idle 修改。'
        exit 0
    }
    if [[ -f $M_BINARY/core-manifest.json ]]; then
        (cd "$M_BINARY" && timeout 45 "$M_BINARY/V2bX" check-config -c "$stage/config.json") || {
            m_error '新配置本地预检查失败，服务未停止，配置未修改。'; exit 1;
        }
    fi
    [[ $(m_core_file_hash "$M_CONFIG/config.json") == "$before" ]] || { m_error '主配置已被其他操作修改，未覆盖。'; exit 1; }
    [[ ! -L $M_CONFIG/manager-backups ]] || exit 1
    mkdir -p "$M_CONFIG/manager-backups" && chmod 700 "$M_CONFIG/manager-backups" || exit 1
    backup="$M_CONFIG/manager-backups/xray-idle-$(date +%Y%m%d-%H%M%S)-${stage##*.}"
    m_snapshot "$backup" || exit 1
    systemctl is-active --quiet V2bX && was_active=true
    armed=true
    systemctl stop V2bX || exit 1
    install -m 600 "$stage/config.json" "$M_CONFIG/config.json" || exit 1
    if [[ $was_active == true ]]; then systemctl start V2bX && m_health || { m_diagnose; exit 1; }; fi
    armed=false
    rm -f "$M_CONFIG/.xray-idle-skipped"
    m_line '1;32' '  ✓ Xray 空闲超时已改为 300 秒，服务运行检查通过。'
    m_line 36 "  备份：${backup}"
)
# Offered once when the menu opens, so updating the tools alone never restarts nodes.
m_offer_xray_idle() {
    m_installed && [[ ! -e $M_CONFIG/.xray-idle-skipped ]] && m_xray_idle_pending || return 0
    m_xray_idle_migrate || true
}
# Save all overwritten files, including absence and original ownership/mode.
m_snapshot() {
    local dir=$1 file
    mkdir -m 700 "$dir" || return 1
    for file in "${M_FILES[@]}"; do
        [[ ! -L $M_CONFIG/$file && ( ! -e $M_CONFIG/$file || -f $M_CONFIG/$file ) ]] || return 1
        if [[ -e $M_CONFIG/$file ]]; then cp -p "$M_CONFIG/$file" "$dir/$file" || return 1
        else touch "$dir/$file.absent" || return 1; fi
    done
}
m_restore_files() {
    local dir=$1 file ok=true
    for file in "${M_FILES[@]}"; do
        if [[ -f $dir/$file.absent ]]; then rm -f "$M_CONFIG/$file" || ok=false
        else cp -p "$dir/$file" "$M_CONFIG/$file" || ok=false; fi
    done
    [[ $ok == true ]]
}
m_generate() (
    umask 077
    m_need_install && m_lock && m_standard_config || exit 1
    stage=''; backup=''; armed=false; was_active=false; file=''
    M_FILES=(config.json dns.json custom_outbound.json route.json sing_origin.json hy2config.yaml)
    stage=$(mktemp -d "$M_CONFIG/.manager-config.XXXXXX") || exit 1
    m_config_cleanup() {
        local code=$?
        trap - EXIT; trap '' HUP INT TERM
        if [[ $armed == true ]]; then
            if systemctl stop V2bX && m_restore_files "$backup"; then
                if [[ $was_active == true ]]; then systemctl start V2bX || true; fi
                printf '生成配置未完成，已恢复原文件。备份：%s\n' "$backup"
            else printf '恢复不完整，请保持服务停止并检查备份：%s\n' "$backup" >&2; fi
            code=1
        fi
        rm -rf "$stage"
        exit "$code"
    }
    trap m_config_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP
    m_section '◇ 节点配置向导'
    m_line 33 '  ! 将重新生成节点、出站和路由文件，重置相关 SOCKS 规则。'
    m_line 37 '  沿用上游默认拦截规则；原文件及权限会完整备份。'
    m_confirm '继续生成配置？' || exit 2
    m_build_config "$stage" || exit 1
    for file in config.json dns.json custom_outbound.json route.json sing_origin.json; do jq -e . "$stage/$file" >/dev/null || exit 1; done
    m_section '保存与应用'
    m_confirm '确认保存配置并重启整个 V2bX 服务？' || exit 2
    [[ ! -L $M_CONFIG/manager-backups ]] || exit 1
    mkdir -p "$M_CONFIG/manager-backups" && chmod 700 "$M_CONFIG/manager-backups" || exit 1
    backup="$M_CONFIG/manager-backups/config-$(date +%Y%m%d-%H%M%S)-${stage##*.}"
    m_snapshot "$backup" || exit 1
    systemctl is-active --quiet V2bX && was_active=true
    armed=true
    systemctl stop V2bX || exit 1
    for file in "${M_FILES[@]}"; do install -m 600 "$stage/$file" "$M_CONFIG/$file" || exit 1; done
    systemctl start V2bX && m_health || { m_diagnose; exit 1; }
    armed=false
    m_line '1;32' '  ✓ 节点配置已保存，服务运行检查通过。'
    m_line 36 "  备份：${backup}"
)
