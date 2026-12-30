#!/bin/bash
show_help() {
    case $1 in
    api | x25519 | tls | run | uuid | version)
        $is_core_bin help $1 ${@:2}
        ;;
    *)
        [[ $1 ]] && warn "未知选项 '$1'"
        msg "$is_core_name script $is_sh_ver"
        msg "Usage: $is_core [options]... [args]... "
        msg
        help_info=(
            "基本:"
            "   v, version                                      显示当前版本"
            "   ip                                              返回当前主机的 IP"
            "   pbk                                             同等于 $is_core generate reality-keypair"
            "   get-port                                        返回一个可用的端口"
            "   ss2022                                          返回一个可用于 Shadowsocks 2022 的密码\n"
            "一般:"
            "   a, add [protocol] [args... | auto]              添加配置"
            "   tuic <add|info|url|change|delete|migrate|audit|hop> TUIC 专项生命周期管理"
            "   c, change [name] [option] [args... | auto]      更改配置"
            "   d, del [name]                                   删除配置**"
            "   i, info [name]                                  查看配置"
            "   qr [name]                                       二维码信息"
            "   url [name]                                      URL 信息"
            "   log                                             查看日志"
            # "   logerr                                          查看错误日志\n"
            "更改:"
            # "   dp, dynamicport [name] [start | auto] [end]     更改动态端口"
            "   full [name] [...]                               更改多个参数"
            "   id [name] [uuid | auto]                         更改 UUID"
            "   host [name] [domain]                            更改域名"
            "   port [name] [port | auto]                       更改端口"
            "   path [name] [path | auto]                       更改路径"
            "   passwd [name] [password | auto]                 更改密码"
            "   key [name] [Private key | auto] [Public key]    更改密钥"
            # "   type [name] [type | auto]                       更改伪装类型"
            "   method [name] [method | auto]                   更改加密方式"
            "   sni [name] [ ip | domain]                       更改 serverName"
            # "   seed [name] [seed | auto]                       更改 mKCP seed"
            "   new [name] [...]                                更改协议"
            "   web [name] [domain]                             更改伪装网站\n"
            "进阶:"
            "   dns [...]                                       设置 DNS"
            "   dd, ddel [name...]                              删除多个配置**"
            "   fix [name]                                      修复一个配置"
            "   fix-all                                         修复全部配置"
            "   fix-caddyfile                                   修复 Caddyfile"
            "   fix-config.json                                 修复 config.json"
            "   import                                          导入 xray/v2ray 脚本配置\n"
            "管理:"
            "   un, uninstall                                   卸载"
            "   rollback [tx_id] [--dry-run] [--yes]            回滚指定事务，默认最近一次"
            "   u, update [core | sh | caddy] [ver | --latest]  更新; core 默认使用 pinned stable"
            "   u, update core --core-version [ver]             使用指定 sing-box core 版本更新"
            "   U, update.sh                                    更新脚本"
            "   s, status                                       运行状态"
            "   start, stop, restart [caddy]                    启动, 停止, 重启"
            "   t, test                                         测试运行"
            "   reinstall                                       重装脚本\n"
            "测试:"
            # "   client, genc [name]                             显示用于客户端 JSON, 仅供参考"
            "   debug [name]                                    显示一些 debug 信息, 仅供参考"
            "   gen [...]                                       同等于 add, 但只显示 JSON 内容, 不创建文件, 测试使用"
            "   no-auto-tls [...]                               同等于 add, 但禁止自动配置 TLS, 可用于 *TLS 相关协议"
            # "   xapi [...]                                      同等于 $is_core api, 但 API 后端使用当前运行的 $is_core_name 服务\n"
            "其他:"
            "   bbr                                             启用 BBR, 如果支持"
            "   bin [...]                                       运行 $is_core_name 命令, 例如: $is_core bin help"
            "   [...] [...]                                     兼容绝大多数的 $is_core_name 命令, 例如: $is_core_name generate uuid"
            "   h, help                                         显示此帮助界面\n"
        )
        for v in "${help_info[@]}"; do
            msg "$v"
        done
        msg "Backup: 修改关键文件前会在 $is_core_dir/backups/ 创建本地事务备份。"
        msg "Rollback: 使用 $is_core rollback [tx_id] 恢复指定事务，默认最近一次。"
        msg "Alias: 脚本通过带标记的 alias block 管理 ${is_shell_profile:-/root/.bashrc}，修改前会进入备份事务，rollback 可恢复。"
        msg "Alias: 不会删除 alias block 外的用户自定义内容。"
        msg "Version policy: sing-box core 默认使用 pinned stable; 只有显式 --latest 才追 upstream latest。"
        msg "TUIC 推荐: sing-box tuic add --domain example.com --tls acme --port 443 --uuid auto --password auto"
        msg "TUIC 推荐: sing-box tuic add --domain example.com --cert-file /path/fullchain.pem --key-file /path/key.pem"
        msg "TUIC 测试/兼容: sing-box tuic add --insecure --port 10443 --uuid auto --password auto"
        msg "TUIC 兼容: sing-box add tuic [port] [uuid]  # legacy compatibility entry; 不推荐生产使用"
        msg "谨慎使用 del, ddel; 删除前会写入备份事务，但仍应确认目标配置。"
        msg "反馈问题) $(msg_ul https://github.com/${is_sh_repo}/issues) "
        ;;

    esac
}

about() {
    ####### 要点13脸吗只会改我链接的小人 #######
    unset c n m s b
    msg
    msg "$is_core_name site: $(msg_ul https://sing-box.sagernet.org/)"
    msg "$is_core_name core: $(msg_ul https://github.com/${is_core_repo})"
    msg
    ####### 要点13脸吗只会改我链接的小人 #######
}
