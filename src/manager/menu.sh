# CLI compatibility adapted from upstream V2bX.sh (MPL-2.0); menu numbers follow display order.
m_update_tools() (
    stage=''; commit=''; base=''; file=''; expected=''; updated_version=''
    umask 077
    stage=$(mktemp -d /tmp/v2bx-tools.XXXXXX) || exit 1
    trap 'rm -rf "$stage"' EXIT
    m_section '更新管理工具'
    m_line 37 "  当前管理工具版本：${MANAGER_VERSION}；正在检查最新版本。"
    m_fetch 'https://api.github.com/repos/joyefrck/v2bx_Outbound/git/ref/heads/main' "$stage/head.json" || {
        m_error '无法检查管理工具更新，请检查 GitHub 连接后重试。'; exit 1;
    }
    commit=$(jq -er '.object.sha | select(test("^[0-9a-f]{40}$"))' "$stage/head.json") || {
        m_error '无法读取最新管理工具提交，未更新。'; exit 1;
    }
    base="https://raw.githubusercontent.com/joyefrck/v2bx_Outbound/$commit"
    for file in install.sh SHA256SUMS; do
        m_fetch "$base/$file" "$stage/$file" || { m_error '管理工具更新文件下载失败，请重试。'; exit 1; }
    done
    expected=$(awk '$2=="install.sh" && NF==2 {print $1}' "$stage/SHA256SUMS")
    [[ $expected =~ ^[0-9a-f]{64}$ && $(sha256sum "$stage/install.sh" | cut -d ' ' -f 1) == "$expected" ]] || {
        m_error '管理工具更新文件校验失败，未执行更新。'; exit 1;
    }
    bash -n "$stage/install.sh" || { m_error '管理工具安装脚本语法检查失败，未执行更新。'; exit 1; }
    m_confirm '更新到最新管理工具与 SOCKS 助手（不更新内核、不重启节点）？' || exit 2
    bash "$stage/install.sh" --tools-only --commit "$commit" || {
        m_error '管理工具更新失败，请检查上方安装日志后重试。'; exit 1;
    }
    updated_version=$(bash "$M_SELF" --version) && [[ $updated_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
        m_error '安装流程已结束，但无法确认管理工具版本，请重新运行 v2bx 检查。'; exit 1;
    }
    m_line 32 "  ✓ 管理工具已更新：${MANAGER_VERSION} → ${updated_version}"
)
m_uninstall() (
    m_need_install && m_lock || exit 1
    m_confirm '卸载 V2bX 并删除所有节点、出口配置和备份？' || exit 0
    systemctl stop V2bX && systemctl disable V2bX || exit 1
    rm -f "$M_UNIT" && systemctl daemon-reload || exit 1
    rm -rf "$M_BINARY" "$M_CONFIG" || exit 1
    printf 'V2bX 已卸载；保留管理工具，可再次运行 v2bx install。\n'
)
m_service() (
    m_need_install && m_lock || exit 1
    systemctl "$1" V2bX || exit 1
    case $1 in start|restart) m_health || { m_diagnose; exit 1; };; esac
)
m_bbr() (
    m_confirm '运行上游菜单原有 BBR 工具（可能更新系统内核）？' || exit 0
    file=$(mktemp /tmp/v2bx-bbr.XXXXXX) || exit 1
    trap 'rm -f "$file"' EXIT
    m_fetch 'https://raw.githubusercontent.com/ylx2016/Linux-NetSpeed/master/tcpx.sh' "$file" && bash -n "$file" && bash "$file"
)
m_open_ports() {
    m_confirm '放行所有网络端口（停用防火墙并清空 iptables 规则）？' || return 0
    if command -v ufw >/dev/null; then ufw disable || return 1; fi
    if systemctl is-active --quiet firewalld; then systemctl disable --now firewalld || return 1; fi
    if command -v iptables >/dev/null; then
        iptables -P INPUT ACCEPT && iptables -P FORWARD ACCEPT && iptables -P OUTPUT ACCEPT && iptables -F || return 1
    fi
}
m_show_status() {
    local state line active='' sub='' load='' enabled='' status='未知（无法读取服务状态）' autostart='未知' tone=33
    if ! m_installed; then
        m_line 33 '  V2bX 状态：未安装'
        return 0
    fi
    if state=$(systemctl show V2bX --property=LoadState,ActiveState,SubState 2>/dev/null); then
        while IFS= read -r line; do
            case $line in LoadState=*) load=${line#*=};; ActiveState=*) active=${line#*=};; SubState=*) sub=${line#*=};; esac
        done <<< "$state"
        if [[ $load == not-found ]]; then
            status='服务未注册'
        elif [[ $sub == auto-restart ]]; then
            status='重启中'
        else
            case $active in
                active) if [[ $sub == running ]]; then status='已运行'; else status='未运行'; fi;;
                inactive) status='未运行';;
                failed) status='启动失败';;
                activating) status='启动中';;
                deactivating) status='停止中';;
                reloading) status='重新加载中';;
            esac
        fi
    fi
    enabled=$(systemctl is-enabled V2bX 2>/dev/null) || :
    case $enabled in
        enabled) autostart='是';;
        enabled-runtime) autostart='否（仅本次运行期间启用）';;
        disabled|static|indirect|masked|masked-runtime|not-found) autostart='否';;
    esac
    case $status in 已运行) tone=32;; 启动失败|服务未注册) tone=31;; esac
    m_line "$tone" "  V2bX 状态：${status}"
    if [[ $autostart == 是 ]]; then tone=32; else tone=33; fi
    m_line "$tone" "  是否开机自启：${autostart}"
}
m_logs() (
    # Catch Ctrl+C in this viewing session so it does not close the parent menu.
    trap ':' INT
    local code
    m_line 37 "正在持续查看最近 100 条及新增日志；按 Ctrl+C ${1:-结束查看}。"
    journalctl -u V2bX -n 100 --no-pager -f
    code=$?
    [[ $code == 130 ]] && return 0
    return "$code"
)
m_menu() {
    local choice
    m_offer_xray_idle
    while true; do
        m_banner
        m_show_status
        m_section '◇ 节点与出口'
        m_option 1 '修改配置（节点管理）'
        m_option 2 '生成节点配置'
        m_option 3 'SOCKS 出口管理'
        m_option 4 '查看 V2bX 状态'
        m_option 5 '查看日志'
        m_section '↻ 服务控制'
        m_option 6 '启动 V2bX'
        m_option 7 '停止 V2bX'
        m_option 8 '重启 V2bX'
        m_option 9 '设置开机自启'
        m_option 10 '取消开机自启'
        m_section '⚙ 安装与维护'
        m_option 11 '安装 V2bX'
        m_option 12 '更新管理工具到最新版（含 SOCKS 助手）'
        m_option 13 '官方内核更新与回滚'
        m_option 14 '查看 V2bX 版本'
        m_option 15 '生成 X25519 密钥'
        m_option 16 '安装 BBR'
        m_option 17 '放行所有网络端口'
        m_option 18 '卸载 V2bX'
        printf '\n'; m_option 19 '退出 · 下次见'
        m_ask '请选择 [1-19]' || return 0; choice=$M_REPLY
        case $choice in
            1) m_edit;; 11) m_install_flow;;
            13) m_core_menu;;
            18) m_uninstall;; 6) m_service start;; 7) m_service stop;; 8) m_service restart;;
            4) systemctl status V2bX --no-pager;; 5) m_logs '返回菜单';;
            9) m_service enable;; 10) m_service disable;; 16) m_bbr;;
            14) m_need_install && "$M_BINARY/V2bX" version;; 15) m_need_install && "$M_BINARY/V2bX" x25519;;
            12) m_update_tools && exec bash "$M_SELF";;
            2) m_generate && [[ -f $M_CONFIG/config.json ]] && m_offer_socks;;
            17) m_open_ports;; 19) return 0;; 3) m_socks;; *) m_line 33 '请输入 1-19。';;
        esac
    done
}
m_help() {
    printf '%s\n' 'V2bX 安装与可选 SOCKS 出口管理' \
      'v2bx / V2bX         打开统一菜单' \
      'v2bx install [版本]  安装内核并引导配置；已有安装不重装' \
      'v2bx config         引导修改、新增或删除节点' \
      'v2bx generate       生成节点配置并可选配置 SOCKS' \
      'v2bx socks          打开 SOCKS 出口助手' \
      'v2bx update [core-vX.Y.Z] 后台更新已验证内核' \
      'v2bx core-versions   查看安装 / 官方 / 已适配内核版本' \
      'v2bx core-job        查看后台更新或回滚结果' \
      'v2bx core-rollback   后台回滚到上次更新前的内核' \
      'v2bx update_shell   更新本仓库管理工具与助手' \
      'v2bx xray-idle      将 Xray 空闲超时从 30 秒改为 300 秒（需重启）' \
      'v2bx start|stop|restart|status|enable|disable|log|config|uninstall|x25519|version' \
      'v2bx --version      查看管理工具版本；v2bx-socks 保持兼容'
}
m_main() {
    if [[ ${1:-} == __core-worker ]]; then m_core_job_worker "${2:-}"; return $?; fi
    case ${1:-} in --help|-h) m_help; return 0;; --version) printf '%s\n' "$MANAGER_VERSION"; return 0;;
        ''|install|generate|socks|update|core-versions|core-job|core-rollback|update_shell|xray-idle|start|stop|restart|status|enable|disable|log|config|uninstall|x25519|version) ;;
        *) m_help; return 1;; esac
    [[ $EUID == 0 ]] || { m_error '请使用 root 用户运行。'; return 1; }
    m_platform && m_dependencies || return 1
    umask 077
    case ${1:-} in ''|install|generate|socks|update_shell|xray-idle|config|uninstall)
        exec 9<>/dev/tty || { m_error '请在交互终端运行。'; return 1; };; esac
    case ${1:-} in
        '') m_menu;; install) m_install_flow "${2:-}";;
        generate) m_generate && [[ -f $M_CONFIG/config.json ]] && m_offer_socks;;
        socks) m_socks;; update) m_core_job_submit update "${2:-}";;
        core-versions) m_core_versions;; core-job) m_core_job_show;; core-rollback) m_core_job_submit rollback;;
        update_shell) m_update_tools;; xray-idle) m_xray_idle_migrate;; start|stop|restart|enable|disable) m_service "$1";;
        status) systemctl status V2bX --no-pager;; log) m_logs;;
        config) m_edit;; uninstall) m_uninstall;; x25519|version) m_need_install && "$M_BINARY/V2bX" "$1";;
    esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then m_main "$@"; fi
