#!/bin/bash
set -e

# github代理
readonly GITHUB_PROXY="https://ghfast.top/"

# ssh其他主机的用户名和密码（默认当前主机的用户和密码）
declare -r USER_NAME=$USER USR_PASSWORD="guxiaotu"
readonly POD_CIDR="10.244.0.0/16"

# master的公网ip
PUBLIC_IP=""
# PUBLIC_IP=$(curl --ipv4 -s ifconfig.me)
# 本机ip
MASTER_IP=$(hostname -I | awk '{print $1}')
readonly PUBLIC_IP MASTER_IP

# 自定义master和worker列表
declare -A MASTERS=(
	["127.0.0.1"]=$(hostname)
	["${MASTER_IP}"]=$(hostname)
)
# worker的IP和主机名
declare -A WORKERS=()

# 仅在PUBLIC_IP非空时添加键值对
[[ -n "${PUBLIC_IP}" ]] && MASTERS["${PUBLIC_IP}"]=$(hostname)

# 配置终端输出颜色
declare -r GREEN='\033[32m' BLUE='\033[34m' RESET_COLOR='\033[0m'

# 配置目录
readonly USR="/usr/local"
readonly USR_BIN="${USR}/bin"
readonly SYSTEMD_SERVICE="/etc/systemd/system"
readonly CONTAINERD_ETC="/etc/containerd"
readonly CNI_ETC="/etc/cni/net.d"
readonly CNI_BIN="/opt/cni/bin"
readonly PROFILE_ETC="/etc/profile.d"
readonly CERTS_D="${CONTAINERD_ETC}/certs.d"
readonly K8S_ETC="/etc/kubernetes"
readonly KUBE_CONFIG="${K8S_ETC}/admin.conf"
readonly K8S_PKI="/etc/kubernetes/pki"
readonly ETCD_PKI="${K8S_PKI}/etcd"

init_master_worker() {
	echo -e "${GREEN}******************设置所有master和worker主机名和hosts解析，时区*******************${RESET_COLOR}"
	# 批量添加master主机名解析
	for ip in "${!MASTERS[@]}"; do echo "${ip} ${MASTERS[$ip]}" >>/etc/hosts; done
	# 批量添加worker主机名解析
	for ip in "${!WORKERS[@]}"; do echo "${ip} ${WORKERS[$ip]}" >>/etc/hosts; done
}

# 获得当前系统和架构
# shellcheck disable=SC1091
. /etc/os-release

case $(uname -m) in
"x86_64")
	readonly ARCH="amd64"
	;;
"aarch64" | "arm64")
	readonly ARCH="arm64"
	;;
*)
	echo "其余架构: $(uname -m)"
	exit 1
	;;
esac

# 修改欧拉的cgroups为v2
change_cgroups() {
	if [[ $ID =~ ^(openEuler|hce)$ ]] && [[ $(findmnt -no FSTYPE /sys/fs/cgroup) == tmpfs ]]; then
		echo -e "${GREEN}******************系统为$ID，需要修改文件系统从tmpfs(cgroup1)到cgroup2，重启后继续执行该脚本***************${RESET_COLOR}"
		# echo -e "${BLUE}******************************设置自动挂载cgroup2文件系统************************${RESET_COLOR}"
		# 修改配置文件，确保自动挂载cgroupsv1
		# if ! grep -q 'none /sys/fs/cgroup cgroup2 defaults 0 0' /etc/default/grub; then
		# 	echo "none /sys/fs/cgroup cgroup2 defaults 0 0" >>/etc/fstab
		# fi
		# 修改grub启动文件
		# echo -e "${BLUE}**********************************重建grub引导文件******************************${RESET_COLOR}"
		# if ! grep -q 'systemd.unified_cgroup_hierarchy=1' /etc/default/grub; then
		# 	sed -i 's/GRUB_CMDLINE_LINUX="/&systemd.unified_cgroup_hierarchy=1 /' /etc/default/grub
		# fi
		# grub2-mkconfig -o /boot/grub2/grub.cfg

		# 推荐使用grubby方式修改cgroup2，以便随时回退cgroup1
		grubby --update-kernel=ALL --args="systemd.unified_cgroup_hierarchy=1"
		# 回退到cgroupsv1
		# grubby --update-kernel=ALL --remove-args="systemd.unified_cgroup_hierarchy"
		reboot
		sleep 10
	fi
}

install_soft() {
	echo -e "${GREEN}*************安装jq sshpass openssl ethtool iptables socat conntrack ipset ipvsadm kmod*************${RESET_COLOR}"
	case $ID in
	"debian" | "ubuntu" | "linuxmint" | "pop" | "kali" | "raspbian")
		# 设置NEEDRESTART_MODE环境变量，安装软件后自动重启服务
		export NEEDRESTART_MODE=a
		apt update && apt install -y bash-completion tar jq sshpass openssl ufw ethtool iptables socat conntrack ipset ipvsadm
		systemctl disable --now ufw
		;;
	"centos" | "anolis" | "alinux" | "hce" | "fedora" | "rhel" | "openEuler" | "ol" | "amzn" | "rocky" | "almalinux")
		dnf install -y bash-completion tar jq openssl firewalld ethtool iptables socat conntrack-tools ipset ipvsadm iproute-tc kmod
		dnf clean all
		systemctl disable --now firewalld

		echo -e "${GREEN}***************************关闭selinux*******************************${RESET_COLOR}"
		# 有些云主机可能未安装selinux或者禁止
		setenforce 0 || true
		sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config
		;;
	*)
		echo "未知操作系统！"
		exit 1
		;;
	esac
}

get_version() {
	local -r tag_name=$(curl --ipv4 -s "https://api.github.com/repos/$1/releases/latest" | jq -r '.tag_name')
	echo "${tag_name}"
}

init_version() {
	# 获取所有组件的最新版本
	YQ_VERSION=$(get_version "mikefarah/yq")
	CONTAINERD_VERSION=$(get_version "containerd/containerd")
	NERDCTL_VERSION=$(get_version "containerd/nerdctl")
	RUNC_VERSION=$(get_version "opencontainers/runc")
	CNI_PLUGINS_VERSION=$(get_version "containernetworking/plugins")
	ETCD_VERSION=$(get_version "etcd-io/etcd")
	K8S_VERSION=$(get_version "kubernetes/kubernetes")
	CRICTL_VERSION=$(get_version "kubernetes-sigs/cri-tools")
	HELM_VERSION=$(get_version "helm/helm")
	BUILDKIT_VERSION=$(get_version "moby/buildkit")
	CALICO_VERSION=$(get_version "projectcalico/calico")
	CILIUM_CLI_VERSION=$(get_version "cilium/cilium-cli")

	# test
	# YQ_VERSION=v4.45.1 CONTAINERD_VERSION=v2.1.1 NERDCTL_VERSION=v2.0.5 RUNC_VERSION=v1.3.0 CNI_PLUGINS_VERSION=v1.7.1 ETCD_VERSION=v3.6.0
	# K8S_VERSION=v1.33.1 CRICTL_VERSION=v1.33.1 HELM_VERSION=v3.18.0 BUILDKIT_VERSION=v0.21.1 CALICO_VERSION=v3.30.0 CILIUM_CLI_VERSION=v0.18.3

	readonly YQ_VERSION CONTAINERD_VERSION NERDCTL_VERSION RUNC_VERSION CNI_PLUGINS_VERSION ETCD_VERSION K8S_VERSION CRICTL_VERSION HELM_VERSION BUILDKIT_VERSION CALICO_VERSION CILIUM_CLI_VERSION
}

# 配置内核模块加载
modprobe_modules() {
	echo -e "${GREEN}****************************配置内核模块加载*********************************${RESET_COLOR}"
	mkdir -p /etc/modules-load.d/
	tee /etc/modules-load.d/k8s.conf >/dev/null <<-EOF
		overlay
		br_netfilter
	EOF
	modprobe overlay && modprobe br_netfilter # 手动加载此模块
}

# IP数据包转发和网桥过滤
custom_kernel() {
	echo -e "${GREEN}****************************IP数据包转发和网桥过滤**************************${RESET_COLOR}"
	mkdir -p /etc/sysctl.d/

	# openeuler的特殊处理
	if [[ $ID == "openEuler" ]]; then
		sed -i "s/net.ipv4.ip_forward=0/net.ipv4.ip_forward=1/" /etc/sysctl.conf
		tee -a /etc/sysctl.conf >/dev/null <<-EOF
			net.bridge.bridge-nf-call_ip6tables=1
			net.bridge.bridge-nf-call_iptables=1
		EOF
	else
		tee /etc/sysctl.d/k8s.conf >/dev/null <<-EOF
			net.bridge.bridge-nf-call_ip6tables=1
			net.bridge.bridge-nf-call_iptables=1
			net.ipv4.ip_forward=1
		EOF
	fi

	sysctl --system # 加载内核参数
}

# ipvs模式
ipvs_mode() {
	tee /etc/modules-load.d/ipvs.conf >/dev/null <<-EOF
		ip_vs
		ip_vs_rr
		ip_vs_wrr
		ip_vs_sh
		nf_conntrack
	EOF
	# 加载ipvs模块
	modprobe -- ip_vs{,_rr,_wrr,_sh} && modprobe -- nf_conntrack
}

# 关闭swap和防火墙
close_swap() {
	echo -e "${GREEN}********************************关闭swap*********************************${RESET_COLOR}"
	swapoff -a #临时关闭swap
	# 永久关闭，修改后需要重启，云主机可能不支持swap
	[[ -e "/etc/fstab" ]] && sed -i '/swap.img/ s/^/#/' /etc/fstab
}

# 检查二进制命令工具是否存在
command_exists() {
	command -v "$@" >/dev/null 2>&1
}

# 安装containerd和runc
install_containerd_runc() {
	echo -e "${GREEN}******************************安装containerd-${CONTAINERD_VERSION}*****************************${RESET_COLOR}"
	if ! command_exists containerd; then
		[[ -z "${CONTAINERD_VERSION}" ]] && echo "获取containerd最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/containerd/containerd/releases/download/${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION#v}-linux-${ARCH}.tar.gz" | tar Czx "${USR}"
	fi
	# 安装systemd文件
	echo -e "${GREEN}******************************配置containerd的systemd文件*****************************${RESET_COLOR}"
	curl --ipv4 -Lo "${SYSTEMD_SERVICE}/containerd.service" "${GITHUB_PROXY}https://raw.githubusercontent.com/containerd/containerd/main/containerd.service"
	systemctl daemon-reload && systemctl enable --now containerd

	echo -e "${GREEN}********************************安装runc-${RUNC_VERSION}*********************************${RESET_COLOR}"
	if ! command_exists runc; then
		[[ -z "${RUNC_VERSION}" ]] && echo "获取runc最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -LO "${GITHUB_PROXY}https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${ARCH}"
		install -m 755 "runc.${ARCH}" "${USR}/sbin/runc" && rm -rf "runc.${ARCH}"
	fi

	echo -e "${GREEN}*************************自定义containerd配置文件*************************${RESET_COLOR}"
	mkdir -p "${CONTAINERD_ETC}"
	containerd config default >"${CONTAINERD_ETC}/config.toml"

	echo -e "${GREEN}***************************配置containerd加速器***************************${RESET_COLOR}"
	# 修改/etc/containerd/config.tom
	sed -i "s|config_path = ''|config_path = '/etc/containerd/certs.d'|" "${CONTAINERD_ETC}/config.toml"
	# 创建/etc/containerd/certs.d/docker.io/hosts.toml，配置加速器
	mkdir -p "${CERTS_D}/docker.io"
	tee "${CERTS_D}/docker.io/hosts.toml" <<-EOF
		server = "https://registry-1.docker.io"
		[host."https://docker.1ms.run"]
		  capabilities = ["pull", "resolve"]
		[host."https://docker.m.daocloud.io"]
		  capabilities = ["pull", "resolve"]
	EOF

	mkdir -p "${CERTS_D}/quay.io"
	tee "${CERTS_D}/quay.io/hosts.toml" <<-EOF
		server = "https://quay.io"
		[host."https://quay.m.daocloud.io"]
		  capabilities = ["pull", "resolve"]
	EOF

	mkdir -p "${CERTS_D}/registry.k8s.io"
	tee "${CERTS_D}/registry.k8s.io/hosts.toml" <<-EOF
		server = "https://registry.k8s.io"
		[host."https://k8s.m.daocloud.io"]
		  capabilities = ["pull", "resolve"]
	EOF

	# 重启containerd
	systemctl daemon-reload && systemctl restart containerd
}

# 安装cni
install_cni() {
	echo -e "${GREEN}******************************安装cni-plugins-${CNI_PLUGINS_VERSION}******************************${RESET_COLOR}"
	mkdir -p "${CNI_BIN}"
	[[ -z ${CNI_PLUGINS_VERSION} ]] && echo "获取cni-plugins最新版本失败，请检查网络！" && exit 1
	curl --ipv4 -L "${GITHUB_PROXY}https://github.com/containernetworking/plugins/releases/download/${CNI_PLUGINS_VERSION}/cni-plugins-linux-${ARCH}-${CNI_PLUGINS_VERSION}.tgz" | tar Czx "${CNI_BIN}"

	echo -e "${GREEN}***************************安装CNI插件配置文件***************************${RESET_COLOR}"
	mkdir -p "${CNI_ETC}"
	tee "${CNI_ETC}/10-containerd-net.conflist" >/dev/null <<-EOF
		{
		  "cniVersion": "1.0.0",
		  "name": "containerd-net",
		  "plugins": [
		    {
		      "type": "bridge",
		      "bridge": "cni0",
		      "isGateway": true,
		      "ipMasq": true,
		      "promiscMode": true,
		      "ipam": {
		        "type": "host-local",
		        "ranges": [
		          [{
		            "subnet": "10.88.0.0/16"
		          }],
		          [{
		            "subnet": "2001:4860:4860::/64"
		          }]
		        ],
		        "routes": [
		          { "dst": "0.0.0.0/0" },
		          { "dst": "::/0" }
		        ]
		      }
		    },
		    {
		      "type": "portmap",
		      "capabilities": {"portMappings": true}
		    }
		  ]
		}
	EOF

	# cilium需要增加loopback配置
	tee "${CNI_ETC}/99-loopback.conf" >/dev/null <<-EOF
		{
			"cniVersion": "1.0.0",
			"name": "lo",
			"type": "loopback"
		}
	EOF
}

# 安装cri-tools
install_cri-tools() {
	echo -e "${GREEN}*****************************安装cri-tools-${CRICTL_VERSION}****************************${RESET_COLOR}"
	if ! command_exists crictl; then
		[[ -z "${CRICTL_VERSION}" ]] && echo "获取cri-tools最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${ARCH}.tar.gz" | tar Czx ${USR_BIN}
	fi
	echo -e "${GREEN}*****************************配置crictl入口****************************${RESET_COLOR}"
	echo 'runtime-endpoint: unix:////var/run/containerd/containerd.sock' >/etc/crictl.yaml
}

# 安装kubectl、kubeadm、kubelet
install_k8s_tools() {
	echo -e "${GREEN}**************安装kubeadm-${K8S_VERSION}、kubelet-${K8S_VERSION}、kubectl-${K8S_VERSION}******************${RESET_COLOR}"
	for k8s_tool in "kubeadm" "kubelet" "kubectl"; do
		if ! command_exists "${k8s_tool}"; then
			[[ -z "${K8S_VERSION}" ]] && echo "获取${k8s_tool}最新版本失败，请检查网络！" && exit 1
			echo -e "${BLUE}**************安装${k8s_tool}-${K8S_VERSION}******************${RESET_COLOR}"
			curl --ipv4 -L -o "${USR_BIN}/${k8s_tool}" "https://dl.k8s.io/release/${K8S_VERSION}/bin/linux/${ARCH}/${k8s_tool}"
			chmod +x "${USR_BIN}/${k8s_tool}"
		fi
	done

	echo -e "${GREEN}**************************配置kubelet.service***************************${RESET_COLOR}"
	local -r RELEASE_VERSION="v0.16.2"
	curl --ipv4 -sSL "${GITHUB_PROXY}https://raw.githubusercontent.com/kubernetes/release/${RELEASE_VERSION}/cmd/krel/templates/latest/kubelet/kubelet.service" | sed "s:/usr/bin:${USR_BIN}:g" | tee "${SYSTEMD_SERVICE}/kubelet.service" >/dev/null

	echo -e "${GREEN}**************************配置kubeadm.conf***************************${RESET_COLOR}"
	mkdir -p "${SYSTEMD_SERVICE}/kubelet.service.d"
	curl --ipv4 -sSL "${GITHUB_PROXY}https://raw.githubusercontent.com/kubernetes/release/${RELEASE_VERSION}/cmd/krel/templates/latest/kubeadm/10-kubeadm.conf" | sed "s:/usr/bin:${USR_BIN}:g" | tee "${SYSTEMD_SERVICE}/kubelet.service.d/10-kubeadm.conf" >/dev/null
	systemctl enable --now kubelet
}

install_etcd-cli() {
	echo -e "${GREEN}****************安装etcdctl-${ETCD_VERSION}和etcdutl-${ETCD_VERSION}******************${RESET_COLOR}"
	if ! command_exists etcdctl; then
		[[ -z "${ETCD_VERSION}" ]] && echo "获取etcdctl最新版本失败，请检查网络！" && exit 1
		# 下载并解压（仅提取 etcdctl和etcdutl）
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/etcd-io/etcd/releases/download/${ETCD_VERSION}/etcd-${ETCD_VERSION}-linux-${ARCH}.tar.gz" |
			tar Czx "${USR_BIN}" --strip-components=1 "etcd-${ETCD_VERSION}-linux-${ARCH}"/{etcdctl,etcdutl}
	fi

	# 将所有master节点ip添加入etcd的endpoints
	local -a ETCD_ENDPOINT=()
	for master in "${!MASTERS[@]}"; do ETCD_ENDPOINT+=("https://${master}:2379"); done

	local ETCD_ENDPOINTS
	ETCD_ENDPOINTS=$(
		IFS=','
		echo "${ETCD_ENDPOINT[*]}"
	)

	# 配置etcdctl环境变量
	tee "${PROFILE_ETC}/etcdctl.sh" >/dev/null <<-EOF
		# 指定 etcd 集群端点（多个地址用逗号分隔）
		export ETCDCTL_ENDPOINTS="${ETCD_ENDPOINTS}"

		# TLS 证书路径（适用于加密集群）
		export ETCDCTL_CACERT="${ETCD_PKI}/ca.crt"
		export ETCDCTL_CERT="${ETCD_PKI}/server.crt"
		export ETCDCTL_KEY="${ETCD_PKI}/server.key"
	EOF
}

# 安装helm
install_helm() {
	if ! command_exists helm; then
		echo -e "${GREEN}****************安装helm-${HELM_VERSION}******************${RESET_COLOR}"
		[[ -z "${HELM_VERSION}" ]] && echo "获取helm最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -LO "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
		tar zxf "helm-${HELM_VERSION}-linux-${ARCH}.tar.gz" && rm "helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
		install -o root -m 755 "linux-${ARCH}/helm" "${USR_BIN}" && rm -rf "linux-${ARCH}"
	fi
	# 安装helm命令补全
	echo 'source <(helm completion bash)' >"${PROFILE_ETC}/helm.sh"
}

install_yq() {
	echo -e "${GREEN}****************************安装yq-${YQ_VERSION}**************************${RESET_COLOR}"
	# 检查是否安装了yq
	if ! command_exists yq; then
		[[ -z "${YQ_VERSION}" ]] && echo "获取yq最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${ARCH}.tar.gz" |
			tar Czx "${USR_BIN}" --strip-components=1 "./yq_linux_${ARCH}"
		mv "${USR_BIN}/yq_linux_${ARCH}" "${USR_BIN}/yq"
	fi
}

kubeadm_config() {
	echo -e "${GREEN}*****************生成kubeadm-config.yaml（ipvs模式）*****************${RESET_COLOR}"
	kubeadm config print init-defaults >"$HOME/kubeadm-config.yaml"

	sed -i -e "s|name: node|name: $(hostname)|" \
		-e "s|1.2.3.4|${MASTER_IP}|" \
		-e "s|87600h0m0s|876000h0m0s|g" \
		-e "s|8760h0m0s|876000h0m0s|g" \
		-e "s|kubernetesVersion: .*|kubernetesVersion: ${K8S_VERSION}|" \
		-e "/networking:/a \  podSubnet: ${POD_CIDR}" \
		"$HOME/kubeadm-config.yaml"

	# 修改使用镜像
	# sed -i "s|registry.k8s.io|registry.aliyuncs.com/google_containers|g" "$HOME/kubeadm-config.yaml"

	# 增加cetSANs配置
	sed -i -e "s|apiServer: {}|apiServer:|" \
		-e "/apiServer:/a\  certSANs:\n" \
		"$HOME/kubeadm-config.yaml"

	# 批量添加主机（包括公网IP）配置
	for master in "${!MASTERS[@]}"; do sed -i "/certSANs:/a\  - ${master}" "$HOME/kubeadm-config.yaml"; done

	# 增加配置ipvs
	tee -a "$HOME/kubeadm-config.yaml" >/dev/null <<-EOF
		---
		apiVersion: kubeproxy.config.k8s.io/v1alpha1
		kind: KubeProxyConfiguration
		mode: ipvs
	EOF

	echo -e "${GREEN}**********************使用yq工具验证kubeadm-config.yaml***********************${RESET_COLOR}"
	install_yq
	yq eval '.' "$HOME/kubeadm-config.yaml"

}

kubeadm_init() {
	echo -e "${GREEN}**********************初始化k8s-${K8S_VERSION}集群***********************${RESET_COLOR}"
	kubeadm init --config "$HOME/kubeadm-config.yaml"

	# 配置k8s命令补全
	tee "${PROFILE_ETC}/k8s.sh" >/dev/null <<-EOF
		source <(kubectl completion bash) 
		source <(kubeadm completion bash)
		source <(crictl completion bash)
	EOF

	# 配置KUBECONFIG
	mkdir -p "$HOME/.kube"
	cp -i "${KUBE_CONFIG}" "$HOME/.kube/config"
	chown "$(id -u)":"$(id -g)" "$HOME/.kube/config"

	# 去除master节点污点
	echo -e "${GREEN}*******************去除所有节点（包括master）污点*********************${RESET_COLOR}"
	kubectl taint nodes --all node-role.kubernetes.io/control-plane:NoSchedule-
}

# 安装calico
install_calico() {
	echo -e "${GREEN}***********************安装calico-${CALICO_VERSION}************************${RESET_COLOR}"
	helm repo add projectcalico https://projectcalico.docs.tigera.io/charts
	helm repo update
	helm install calico projectcalico/tigera-operator \
		--namespace tigera-operator --create-namespace \
		--set installation.calicoNetwork.ipPools[0].cidr=${POD_CIDR}

	echo -e "${GREEN}**********************安装calico-cli-${CALICO_VERSION}*********************${RESET_COLOR}"
	if ! command_exists calicoctl; then
		[[ -z "${CALICO_VERSION}" ]] && echo "获取calicoctl最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -LO "${GITHUB_PROXY}https://github.com/projectcalico/calico/releases/download/${CALICO_VERSION}/calicoctl-linux-${ARCH}"
		install -o root -m 0755 "calicoctl-linux-${ARCH}" "${USR_BIN}/calicoctl" && rm -rf "calicoctl-linux-${ARCH}"
	fi
}

# shellcheck disable=SC2046
uninstall_calico() {
	echo -e "${GREEN}***********************卸载calico************************${RESET_COLOR}"
	# 卸载
	helm uninstall calico --namespace tigera-operator

	# 清理crd资源
	kubectl delete crd $(kubectl get crd | grep -E 'projectcalico\.org|tigera\.io' | awk '{print $1}')
	kubectl delete namespace tigera-operator # 如果存在
	# crictl rmi -q $(crictl images -qf "reference=calico")
	# crictl rmi -q $(crictl images -qf "reference=tigera")
	rm -rf "${CNI_ETC}"/*calico* "${USR_BIN}/calicoctl"
}

# 安装cilium（需要内核4.8以上）
install_cilium() {
	echo -e "${GREEN}**********************安装cilium-${CILIUM_CLI_VERSION}************************${RESET_COLOR}"
	# 安装添加Cilium仓库
	helm repo add cilium https://helm.cilium.io/
	helm repo update
	helm install cilium cilium/cilium --namespace kube-system \
		--set operator.replicas=1 \
		--set ipam.operator.clusterPoolIPv4PodCIDRList=${POD_CIDR}

	echo -e "${GREEN}********************安装cilium-cli-${CILIUM_CLI_VERSION}**********************${RESET_COLOR}"
	if ! command_exists cilium; then
		[[ -z "${CILIUM_CLI_VERSION}" ]] && echo "获取cilium最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/cilium/cilium-cli/releases/download/${CILIUM_CLI_VERSION}/cilium-linux-${ARCH}.tar.gz" | tar Czx "${USR_BIN}"
	fi
	# 安装命令补全
	echo 'source <(cilium completion bash)' >"${PROFILE_ETC}/cilium.sh"
}

# shellcheck disable=SC2046
uninstall_cilium() {
	echo -e "${GREEN}**********************卸载cilium*************************${RESET_COLOR}"
	helm uninstall cilium -n kube-system
	# shellcheck disable=SC2046
	kubectl delete crd $(kubectl get crd | grep 'cilium.io' | awk '{print $1}')
	# crictl rmi -q $(crictl images -qf "reference=cilium")F
	rm -rf "${CNI_ETC}/05-cilium.conflist" "${USR_BIN}/cilium" "${PROFILE_ETC}/cilium.sh"
	mv "${CNI_ETC}/10-containerd-net.conflist.cilium_bak" "${CNI_ETC}/10-containerd-net.conflist"
	mv "${CNI_ETC}/99-loopback.conf.cilium_bak" "${CNI_ETC}/99-loopback.conf"
}

# 安装nerdctl
install_nerdctl() {
	echo -e "${GREEN}***********************安装nerdctl-${NERDCTL_VERSION}***********************${RESET_COLOR}"
	if ! command_exists nerdctl; then
		[[ -z "${NERDCTL_VERSION}" ]] && echo "获取cilium最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/containerd/nerdctl/releases/download/${NERDCTL_VERSION}/nerdctl-${NERDCTL_VERSION#v}-linux-${ARCH}.tar.gz" | tar Czx ${USR_BIN}
	fi
	# 生成补全规则文件
	echo 'source <(nerdctl completion bash)' >"${PROFILE_ETC}/nerdctl.sh"

	# 设置默认k8s默认空间为k8s.io而不是default
	mkdir -p /etc/nerdctl && echo 'namespace = "k8s.io"' >/etc/nerdctl/nerdctl.toml

	install_buildkit
}

uninstall_nerdctl() {
	uninstall_buildkit
	echo -e "${GREEN}***********************卸载nerdctl***********************${RESET_COLOR}"
	rm -rf /etc/nerdctl "${PROFILE_ETC}/nerdctl.sh" "${USR_BIN}/nerdctl"
}

# 安装buildkit
install_buildkit() {
	echo -e "${GREEN}*********************安装buildkit-${BUILDKIT_VERSION}************************${RESET_COLOR}"
	if ! command_exists buildkitd; then
		[[ -z "${BUILDKIT_VERSION}" ]] && echo "获取buildkit最新版本失败，请检查网络！" && exit 1
		curl --ipv4 -L "${GITHUB_PROXY}https://github.com/moby/buildkit/releases/download/${BUILDKIT_VERSION}/buildkit-${BUILDKIT_VERSION}.linux-${ARCH}.tar.gz" | tar Czx "${USR}"
	fi
	# 配置systemd文件
	tee "${SYSTEMD_SERVICE}/buildkitd.service" >/dev/null <<-EOF
		[Unit]
		Description=BuildKit Daemon
		After=network.target

		[Service]
		ExecStart=/usr/local/bin/buildkitd --oci-worker=true --containerd-worker=false
		Restart=always
		User=root
		Group=root

		[Install]
		WantedBy=multi-user.target
	EOF

	systemctl daemon-reload && systemctl enable --now buildkitd # 开机自启
}

uninstall_buildkit() {
	echo -e "${GREEN}***********************卸载buildkit***********************${RESET_COLOR}"
	systemctl disable --now buildkitd
	rm -rf "${SYSTEMD_SERVICE}/buildkitd.service" "${USR_BIN}/build*"
	systemctl daemon-reload && systemctl reset-failed
}

reset() {
	echo -e "${GREEN}***********************卸载重置k8s-${K8S_VERSION}集群***********************${RESET_COLOR}"
	kubeadm reset -f && rm -rf "$HOME/.kube"
}

uninstall_k8s() {
	echo -e "${GREEN}********************彻底卸载k8s和清理其余二进制组件********************${RESET_COLOR}"
	reset
	ipvsadm --clear
	crictl rmi -a
	systemctl disable --now containerd kubelet
	rm -rf "$HOME"/kubeadm-config.yaml ${CNI_ETC} "${USR_BIN}"/{kubeadm,kubectl,kubelet,containerd*,crictl,ctr,helm,etcdctl,etcdutl,yq} "${USR}"/sbin/runc \
		"${SYSTEMD_SERVICE}"/{containerd.service,kubelet.service,kubelet.service.d} \
		/etc/{cni,containerd,crictl.yaml} /var/lib/etcd /run/containerd /opt/{cni,containerd/} \
		"${PROFILE_ETC}"/{k8s.sh,helm.sh,etcdctl.sh}
	systemctl daemon-reload && systemctl reset-failed

	echo -e "${GREEN}********************删除hosts主机名解析********************${RESET_COLOR}"
	# 批量删除master主机名解析
	for ip in "${!MASTERS[@]}"; do sed -i "/${MASTERS[$ip]}/d" /etc/hosts; done
	# 批量删除worker主机名解析
	for ip in "${!WORKERS[@]}"; do sed -i "/${WORKERS[$ip]}/d" /etc/hosts; done
}

install_common() {
	change_cgroups
	init_master_worker
	install_soft
	init_version
	modprobe_modules
	custom_kernel
	ipvs_mode
	close_swap
	install_containerd_runc
	install_cni
	install_cri-tools
	install_k8s_tools
}

install_k8s() {
	install_common
	install_etcd-cli
	kubeadm_config
	kubeadm_init
	install_helm
	install_cilium
}

join_common() {
	# 设置SSHPASS环境变量
	export SSHPASS="${USR_PASSWORD}"

	for new_ip in $1; do
		# 某些公司喜欢用动态密码管理，而不是ssh密钥管理
		# if [ ! -f "$HOME/.ssh/id_rsa.pub" ]; then
		# 	ssh-keygen -t rsa -N "" -f "$HOME/.ssh/id_rsa"
		# fi
		# sshpass -e ssh-copy-id -o StrictHostKeyChecking=no "${USER_NAME}@${new_ip}"

		# 每台主机初始化hosts解析
		# shellcheck disable=SC2002
		cat install-k8s.sh | sshpass -e ssh "${USER_NAME}@${new_ip}" "bash -s" install-common

		sshpass -e ssh "${new_ip}" "$2"

		if [ "$3" = "worker" ]; then
			echo -e "${BLUE}**********************worker节点${new_ip}已经加入*********************${RESET_COLOR}"
		elif [ "$3" = "master" ]; then
			# 新的master主机执行命令
			sshpass -e ssh -o StrictHostKeyChecking=no "${USER_NAME}@${new_ip}" <<-'EOF'
				mkdir -p $HOME/.kube
				cp -i /etc/kubernetes/admin.conf $HOME/.kube/config
				chown $(id -u):$(id -g) $HOME/.kube/config
				echo 'source <(kubectl completion bash)' > /etc/profile.d/k8s.sh
				echo 'source <(kubeadm completion bash)' >> /etc/profile.d/k8s.sh
				echo 'source <(crictl completion bash)' >> /etc/profile.d/k8s.sh
			EOF
			echo -e "${BLUE}**********************master节点${new_ip}已经加入*********************${RESET_COLOR}"
		else
			echo -e "${BLUE}*******************************未知类型节点***************************${RESET_COLOR}"
		fi
	done
}

join_worker() {
	JOIN_WORKER_CMD=$(kubeadm token create --print-join-command)
	join_common "${!WORKERS[@]}" "${JOIN_WORKER_CMD}" "worker"
}

join_master() {
	CERT_KEY=$(kubeadm init phase upload-certs --upload-certs 2>/dev/null | tail -1)
	JOIN_MASTER_CMD="$(kubeadm token create --print-join-command) --control-plane --certificate-key ${CERT_KEY}"
	join_common "${!MASTERS[@]}" "${JOIN_MASTER_CMD}" "master"
}

get_info() {
	echo -e "${BLUE}
		cpu: $(grep 'model name' /proc/cpuinfo | uniq | awk -F':' '{print $2}' | tr -d ' ')
		cores: $(nproc)
		memory: $(grep 'MemTotal' /proc/meminfo | uniq | awk -F':' '{print $2}' | tr -d ' ')
		os: $PRETTY_NAME
		arch: ${ARCH}
		kernel: $(uname -r)
		k8s: ${K8S_VERSION}
		containerd: ${CONTAINERD_VERSION}
		runc: ${RUNC_VERSION}
		cni_plugins: ${CNI_PLUGINS_VERSION}
		etcdctl: ${ETCD_VERSION}
		helm: ${HELM_VERSION}
		cilium: ${CILIUM_CLI_VERSION}
		calico: ${CALICO_VERSION}
		${RESET_COLOR}" | tr -d '\t'
}

main() {
	case "$1" in
	"install")
		install_k8s
		echo -e "${GREEN}********************k8s-${K8S_VERSION}安装完成，系统信息如下********************${RESET_COLOR}"
		get_info
		;;
	"check")
		init_version
		get_info
		;;
	"kubeadm-config")
		kubeadm_config
		;;
	"install-common")
		install_common
		;;
	"join-master")
		join_master
		;;
	"join-worker")
		join_worker
		;;
	"install-nerdctl")
		init_version
		install_nerdctl
		;;
	"uninstall-nerdctl")
		uninstall_nerdctl
		;;
	"install-cilium")
		init_version
		install_helm
		install_cilium
		;;
	"uninstall-cilium")
		uninstall_cilium
		;;
	"install-calico")
		init_version
		install_helm
		install_calico
		;;
	"uninstall-calico")
		uninstall_calico
		;;
	"reset")
		reset
		;;
	"uninstall")
		set +e # 关闭严格模式
		uninstall_nerdctl
		uninstall_cilium
		uninstall_calico
		uninstall_k8s
		;;
	*)
		echo "使用参数：install(default cni is cilium) | check | kubeadm-config | reset | uninstall | join-master | join-worker | install-nerdct | uninstall-nerdctl | install-cilium | uninstall-cilium | install-calico | uninstall-calico | install-common"
		echo "离线安装包和安装脚本下载地址：https://cloud.189.cn/web/share?code=feUzqezuUfY3（访问码：nw8q）"
		;;
	esac
}

# 调用 main 方法并传递参数
main "$@"
