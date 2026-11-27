# macOS 断网保护（设计方案）

状态：草案，等待确认。还没有任何实现。

## 1. 目标

断网保护在 macOS 上的行为要和 Windows 版一致：开启 TUN 和断网保护后，即使内核崩溃或被结束，流量也不会绕过 TUN 直连出去。

Windows 版用 WFP（`crates/prism-service/src/killswitch.rs`）实现。它的语义如下：

- 内核通过 TUN 服务启动、并且打开了断网保护时，开始拦截；内核退出后继续拦截。
- 以下流量始终放行：TUN 网卡的地址、回环、内核本身（按程序路径）、局域网和 DHCP。用户还可以按程序路径指定放行哪些应用。
- 规则只存在于服务持有的 WFP 动态会话里。服务停止、崩溃或重启电脑后，规则会自动消失，**机器不会被永久断网**。
- 用户关闭 TUN 或停止内核时，拦截随之解除。

macOS 版第一期的范围：

- 实现以上的基本拦截。
- **不支持按应用放行**。服务的状态里 `kill_switch_apps_supported` 继续返回 `false`，界面上照旧不显示这个选项。
- Tailscale 保护（`tailguard`）仍然只支持 Windows。

## 2. 方案：pf 锚点

macOS 的包过滤器是 `pf`。系统自带的 `/etc/pf.conf` 预留了 `anchor "com.apple/*"`，所以可以把规则加载到子锚点 `com.apple/250.PrismKillSwitch` 里。这样不用修改系统文件，规则也会被正常匹配。

### 2.1 规则

```
# 所有规则都用 quick：第一条匹配的规则直接生效
pass  quick on lo0 all
pass  quick from { 172.19.0.1, 198.18.0.1, fdfe:dcba:9876::1 } to any   # TUN 网卡的地址，和 Windows 版的 TUN_V4/TUN_V6 一致
pass  quick out proto udp from any port 68 to any port 67              # DHCP
pass  quick out inet6 proto udp from any port 546 to any port 547      # DHCPv6
pass  quick out to { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 }
pass  quick out inet6 to { fe80::/10, fc00::/7, ff00::/8 }
pass  quick out group _prismcore                                       # 内核自身的连接，见 2.2
block drop out quick all
```

和 Windows 一样，只拦截出站流量，局域网的地址范围也和 Windows 版相同。

### 2.2 怎么放行内核：专用的组

pf 不能按程序路径匹配，只能按发出连接的 socket 所属的用户或组来匹配（看的是有效用户和有效组）。

- 内核由服务以 root 身份运行，需要 root 才能创建 utun 和修改路由。如果按 `user root` 放行，所有以 root 运行的系统进程都会被放行，等于开了一个很大的口子。
- 所以改为：安装服务时，用 `dscl` 创建一个专用的系统组 `_prismcore`；服务启动内核时，通过 `CommandExt::gid` 把内核的有效组设成 `_prismcore`，有效用户仍然是 root。
- 这样只有 Prism 启动的内核（prism-core、mihomo、sing-box）能直接连接外网。root 权限只取决于用户，不受组的影响，所以不会影响创建 utun 和修改路由。
- 卸载服务时删除这个组。

这一点需要真机验证：三种内核由服务启动后，它们的 socket 是否确实带着这个组，pf 能否匹配上（见第 5 节的测试 2）。

### 2.3 生命周期和保证不会断网

| 时机 | 动作 |
|---|---|
| 开启（`set_kill_switch(true)`） | 执行 `pfctl -E`，记下返回的引用令牌并写入 `run/pf-token`；用 `pfctl -a com.apple/250.PrismKillSwitch -f -` 加载规则 |
| 新装了内核 | 不需要额外处理：按组放行，不依赖具体的程序路径 |
| 解除（关闭 TUN、停止内核、服务正常退出） | `pfctl -a … -F all` 清空锚点，再用 `pfctl -X <令牌>` 释放令牌。其他程序也在用 pf 时，pf 保持开启 |
| **服务启动时** | **无条件清空锚点，并释放上次留下的令牌。** 服务崩溃后会由 launchd（KeepAlive）重新拉起，届时就会清掉残留的规则，相当于 Windows「会话结束即撤销」的语义 |
| 重启电脑 | 运行时加载的规则和 pf 的开启状态都不会保留 |
| 卸载服务 | 清空锚点，释放令牌，删除 `_prismcore` 组 |
| 规则丢失 | 其他程序重新加载 `/etc/pf.conf`（比如系统的「互联网共享」）时，可能会清掉子锚点。断网保护开着时，服务每 5 秒检查一次锚点里的规则，不见了就重新加载，并记一条日志 |

最坏的情况是服务卡死但没有退出，规则就会一直留着。这时可以手动恢复：

```
sudo pfctl -a com.apple/250.PrismKillSwitch -F all
```

手册里要写明这条命令。

## 3. 改动范围（估计）

| 位置 | 内容 | 大约行数 |
|---|---|---|
| `crates/prism-service/src/killswitch_mac.rs`（新文件） | 生成规则文本、加载和清空锚点、管理令牌、检查锚点 | 150–200 |
| `crates/prism-service/src/server.rs` | macOS 版的 `set_kill_switch` 和 `kill_switch_on`，替换现在的「只支持 Windows」；服务启动时清理 | 40 |
| `crates/prism-service/src/main.rs` | 安装和卸载时创建、删除 `_prismcore` 组；启动内核时设置组 | 40 |
| 界面 | 设置页的断网保护开关在 macOS 上显示出来，按应用放行仍然隐藏 | 10–20 |
| 测试 | 规则文本的单元测试；macOS CI 上的真实环境测试（runner 有免密 sudo），见第 5 节 | 100 |
| 文档 | 手册第 11、15 节：去掉「仅 Windows」，补上 macOS 的说明和手动恢复命令 | 20 |

## 4. 风险

1. **会断网**：规则写错，或者清理逻辑有漏洞，用户就会断网。缓解办法：服务启动时总是先清理；在 CI 上验证完整的生命周期；在本机实测前先告诉用户手动恢复的命令。
2. **和其他使用 pf 的软件冲突**：比如其他 VPN、Little Snitch、互联网共享。我们只用自己的子锚点，pf 用引用令牌开关，不会去关别人打开的 pf。即使规则被别人清掉，也有每 5 秒的检查补回来。
3. **`com.apple/*` 锚点是 Apple 的命名空间**：有些 VPN 也这样用，但 Apple 并没有承诺会保留。另一个办法是在主规则集里插入我们自己的锚点，但那就要改动用户正在使用的主规则集，风险更大。第一期先用 `com.apple/*`。
4. **按组放行这一点还没验证过**（见 2.2）。如果验证不通过，退而求其次只能按 `user root` 放行，保护效果会明显变弱。到时我会先停下来和你确认。

## 5. 测试计划

在 macOS CI 上跑（只放 fork 的 `nri`）。runner 有免密 sudo：

1. 打开断网保护：直连（`curl --interface en0`）失败；通过内核访问成功。
2. 内核由服务以 `_prismcore` 组启动后，它自己的连接能通过（验证 2.2）。
3. 结束内核（`kill -9`）：直连仍然失败，也就是保护没有失效。
4. 关闭断网保护：直连恢复，锚点被清空，令牌被释放。
5. 结束服务（`kill -9`）后，launchd 会重新拉起它，残留的规则被清掉。
6. 清空锚点模拟规则丢失：5 秒内规则恢复。

全部通过后，再在你的 Mac 上实测一次。实测前我会先告诉你手动恢复的命令。

## 6. 需要你确认的问题

1. 用 `com.apple/250.PrismKillSwitch` 这个子锚点可以吗？
2. 安装服务时创建系统组 `_prismcore` 可以吗？这会在系统里多出一个组。
3. 第一期不做按应用放行和 Tailscale 保护，可以吗？
4. 局域网放行的范围和 Windows 保持一致，包括 `172.16.0.0/12` 这样的私有网段，可以吗？
