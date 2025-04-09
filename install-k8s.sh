#!/bin/bash
# shellcheck disable=SC2046
# shellcheck disable=SC1091

GREEN='\033[32m'
RESET_COLOR='\033[0m'

# 自定义master和worker列表
MASTERS_IP=()
WORKERS_IP=()

MASTER_IP=$(ip -4 addr show | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | grep -v '127.0.0.1' | head -1)

# GITHUB="https://ghfast.top/"
GITHUB="https://gh-proxy.net/"
ARCH="amd64"

POD_CIDR="192.168.0.0/16"

CONTAINERD_VERSION="2.0.4"
RUNC_VERSION="v1.2.6"
CNI_PLUGINS_VERSION="v1.6.2"
CRICTL_VERSION="v1.32.0"
ETCD_VERSION="v3.5.16"
K8S_RELEASE="$(curl -sSL https://dl.k8s.io/release/stable.txt)"
HELM_VERSION=$(curl -s https://api.github.com/repos/helm/helm/releases/latest | grep 'tag_name' | cut -d '"' -f 4)
NERDCTL_VERSION="2.0.4"
BUILDKIT_VERSION="v0.20.1"
CALICO_VERSION="v3.29.3"
CILIUM_CLI_VERSION=$(curl -s "${GITHUB}https://raw.githubusercontent.com/cilium/cilium-cli/main/stable.txt")

HOST_NAME="k8s-test"

USR="/usr/local"
USR_BIN="${USR}/bin"
SYSTEMD_SERVICE="/etc/systemd/system"
CONTAINERD_ETC="/etc/containerd"
CNI_ETC="/etc/cni/net.d"
CNI_BIN="/opt/cni/bin"
PROFILE_ETC="/etc/profile.d"
CERTS_D="${CONTAINERD_ETC}/certs.d"
K8S_ETC="/etc/kubernetes"
CERT_DIR="${K8S_ETC}/pki"
KUBE_CONFIG="${K8S_ETC}/admin.conf"

# 初始化创建目录，设置主机名和hosts解析，时区
init() {
	echo -e "${GREEN}******************初始化创建目录，设置主机名和hosts解析，时区*******************${RESET_COLOR}"
	mkdir -p "${CERT_DIR}" "${USR_BIN}" "${SYSTEMD_SERVICE}" "${CONTAINERD_ETC}" "${CNI_BIN}" "${CNI_ETC}" "${CERTS_D}"
	hostnamectl set-hostname "${HOST_NAME}"
	echo "${MASTER_IP} $(hostname)" >>/etc/hosts
	timedatectl set-timezone Asia/Shanghai
}

# 配置内核模块加载
modprobe_modules() {
	echo -e "${GREEN}****************************配置内核模块加载*********************************${RESET_COLOR}"
	mkdir -p /etc/modules-load.d/
	sudo tee /etc/modules-load.d/k8s.conf <<-EOF
		overlay
		br_netfilter
	EOF
	modprobe overlay && modprobe br_netfilter # 手动加载此模块
}

# IP数据包转发和网桥过滤
net_bridge_ip_forward() {
	echo -e "${GREEN}****************************IP数据包转发和网桥过滤**************************${RESET_COLOR}"
	mkdir -p /etc/sysctl.d/
	sudo tee /etc/sysctl.d/k8s.conf <<-EOF
		net.bridge.bridge-nf-call_ip6tables = 1
		net.bridge.bridge-nf-call_iptables = 1
		net.ipv4.ip_forward = 1
	EOF
	sysctl --system # 加载内核参数
}

# ipvs模式
ipvs_mode() {
	tee /etc/modules-load.d/ipvs.conf <<-EOF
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
	swapoff -a                            #临时关闭swap
	sed -i '/swap.img/ s/^/#/' /etc/fstab # 永久关闭，修改后需要重启
}

install_soft() {
	echo -e "${GREEN}*************安装openssl ethtool iptables socat conntrack ipset ipvsadm kmod*************${RESET_COLOR}"
	. /etc/os-release
	case "${ID}" in
	"debian" | "ubuntu" | "linuxmint" | "pop" | "kali" | "raspbian")
		apt update && apt install -y ufw curl openssl ethtool iptables socat conntrack ipset ipvsadm
		systemctl disable --now ufw

		;;
	"centos" | "fedora" | "rhel" | "openEuler" | "ol" | "amzn" | "rocky" | "almalinux")
		dnf install -y firewalld curl openssl ethtool iptables socat conntrack-tools ipset ipvsadm iproute-tc kmod
		systemctl disable --now firewalld

		echo -e "${GREEN}***************************关闭selinux*******************************${RESET_COLOR}"
		sudo setenforce 0
		sudo sed -i 's/^SELINUX=.*/SELINUX=disabled/' /etc/selinux/config
		;;
	*)
		echo "未知操作系统！"
		exit 1
		;;
	esac
}

# 安装containerd和runc
install_containerd_runc() {
	echo -e "${GREEN}******************************安装containerd*****************************${RESET_COLOR}"
	curl -L "${GITHUB}https://github.com/containerd/containerd/releases/download/v${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION}-linux-${ARCH}.tar.gz" | sudo tar Czx "${USR}"
	# 安装systemd文件
	curl -Lo "${SYSTEMD_SERVICE}/containerd.service" "${GITHUB}https://raw.githubusercontent.com/containerd/containerd/main/containerd.service"
	systemctl daemon-reload && systemctl enable --now containerd

	echo -e "${GREEN}********************************安装runc*********************************${RESET_COLOR}"
	curl -LO "${GITHUB}https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${ARCH}"
	install -m 755 "runc.${ARCH}" "${USR}/sbin/runc" && rm -rf "runc.${ARCH}"

	echo -e "${GREEN}*************************自定义containerd配置文件*************************${RESET_COLOR}"
	containerd config default >"${CONTAINERD_ETC}/config.toml"
	# 修改配置，可以修改为阿里registry.aliyuncs.com/google_containers，cgroup修改为systemd
	sed -i "s|registry.k8s.io/pause:3.10|registry.aliyuncs.com/google_containers/pause:3.10|g" "${CONTAINERD_ETC}/config.toml"
	# 重启containerd.service
	systemctl daemon-reload && systemctl restart containerd

	echo -e "${GREEN}***************************配置containerd加速器***************************${RESET_COLOR}"
	# 修改/etc/containerd/config.tom
	sed -i "s|config_path = ''|config_path = '/etc/containerd/certs.d'|" "${CONTAINERD_ETC}/config.toml"
	# 创建/etc/containerd/certs.d/docker.io/hosts.toml，配置加速器
	mkdir -p "${CERTS_D}/docker.io"
	tee "${CERTS_D}/docker.io/hosts.toml" <<-EOF
		server = "https://registry-1.docker.io" # Docker Hub 官方仓库地址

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
	echo -e "${GREEN}******************************安装CNI插件******************************${RESET_COLOR}"
	curl -L "${GITHUB}https://github.com/containernetworking/plugins/releases/download/${CNI_PLUGINS_VERSION}/cni-plugins-linux-${ARCH}-${CNI_PLUGINS_VERSION}.tgz" | sudo tar Czx "${CNI_BIN}"
	tee "${CNI_ETC}/10-containerd-net.conflist" <<-EOF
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
	tee "${CNI_ETC}/99-loopback.conf" <<-EOF
		{
			"cniVersion": "1.0.0",
			"name": "lo",
			"type": "loopback"
		}
	EOF
}

# 安装cri-tools
install_cri-tools() {
	echo -e "${GREEN}*****************************安装cri-tools****************************${RESET_COLOR}"
	curl -L ${GITHUB}https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${ARCH}.tar.gz | sudo tar Czx ${USR_BIN}
	# 配置crictl入口
	echo 'runtime-endpoint: unix:////var/run/containerd/containerd.sock' >/etc/crictl.yaml
}

# 安装kubectl、kubeadm、kubelet
install_k8s_tools() {
	echo -e "${GREEN}****************安装kubectl、kubeadm、kubelet******************${RESET_COLOR}"
	sudo curl -L --remote-name-all "https://dl.k8s.io/release/${K8S_RELEASE}/bin/linux/${ARCH}"/{kubeadm,kubelet,kubectl} --output-dir "${USR_BIN}"
	sudo chmod +x "${USR_BIN}"/{kubeadm,kubelet,kubectl}

	# 配置kubelet.service
	RELEASE_VERSION="v0.16.2"
	curl -sSL "${GITHUB}https://raw.githubusercontent.com/kubernetes/release/${RELEASE_VERSION}/cmd/krel/templates/latest/kubelet/kubelet.service" | sed "s:/usr/bin:${USR_BIN}:g" | sudo tee "${SYSTEMD_SERVICE}/kubelet.service"
	# 配置kubeadm.conf
	mkdir -p ${SYSTEMD_SERVICE}/kubelet.service.d
	curl -sSL "${GITHUB}https://raw.githubusercontent.com/kubernetes/release/${RELEASE_VERSION}/cmd/krel/templates/latest/kubeadm/10-kubeadm.conf" | sed "s:/usr/bin:${USR_BIN}:g" | sudo tee "${SYSTEMD_SERVICE}/kubelet.service.d/10-kubeadm.conf"
	systemctl enable --now kubelet
}

install_etcd-cli() {
	echo -e "${GREEN}****************安装etcdctl和etcdutl******************${RESET_COLOR}"
	# 下载并解压（仅提取 etcdctl和etcdutl）
	curl -L "${GITHUB}https://github.com/etcd-io/etcd/releases/download/${ETCD_VERSION}/etcd-${ETCD_VERSION}-linux-${ARCH}.tar.gz" |
		tar Czx "${USR_BIN}" --strip-components=1 "etcd-${ETCD_VERSION}-linux-${ARCH}"/{etcdctl,etcdutl}

	# 将所有master节点ip添加入etcd的endpoints
	ETCD_ENDPOINT=("https://127.0.0.1:2379")
	for master in "${MASTER_IPS[@]}"; do
		ETCD_ENDPOINT+=("https://${master}:2379")
	done
	ETCD_ENDPOINTS=$(
		IFS=','
		echo "${ETCD_ENDPOINT[*]}"
	)

	# 配置etcdctl环境变量
	cat <<-EOF >"${PROFILE_ETC}/etcdctl.sh"
		# 设置使用 etcd v3 API（必须）
		export ETCDCTL_API=3

		# 指定 etcd 集群端点（多个地址用逗号分隔）
		export ETCDCTL_ENDPOINTS="${ETCD_ENDPOINTS}"

		# TLS 证书路径（适用于加密集群）
		export ETCDCTL_CACERT="/etc/kubernetes/pki/etcd/ca.crt"
		export ETCDCTL_CERT="/etc/kubernetes/pki/etcd/server.crt"
		export ETCDCTL_KEY="/etc/kubernetes/pki/etcd/server.key"
	EOF
	source "${PROFILE_ETC}/etcdctl.sh"
}

# 安装helm
install_helm() {
	echo -e "${GREEN}****************安装helm******************${RESET_COLOR}"
	curl -LO "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
	tar zxvf "helm-${HELM_VERSION}-linux-${ARCH}.tar.gz" && rm "helm-${HELM_VERSION}-linux-${ARCH}.tar.gz"
	sudo install -o root -m 755 "linux-${ARCH}/helm" "${USR_BIN}" && rm -rf "linux-${ARCH}"
	# 安装helm命令补全
	echo 'source <(helm completion bash)' >>"${PROFILE_ETC}/helm.sh" && source "${PROFILE_ETC}/helm.sh"
}

kubeadm_config() {
	echo -e "${GREEN}*****************生成kubeadm-config.yaml*****************${RESET_COLOR}"
	kubeadm config print init-defaults >"${HOME}/kubeadm-config.yaml"
	sed -i -e "s|name: node|name: $(hostname)|" \
		-e "s|1.2.3.4|${MASTER_IP}|" \
		-e "s|87600h0m0s|876000h0m0s|g" \
		-e "s|8760h0m0s|876000h0m0s|g" \
		-e "s|1.32.0|${K8S_RELEASE}|" \
		-e "s|registry.k8s.io|registry.aliyuncs.com/google_containers|g" \
		-e "/networking:/a \  podSubnet: ${POD_CIDR}" "${HOME}/kubeadm-config.yaml"

	# 增加配置ipvs
	tee -a "${HOME}/kubeadm-config.yaml" <<-EOF
		---
		apiVersion: kubeproxy.config.k8s.io/v1alpha1
		kind: KubeProxyConfiguration
		mode: ipvs
	EOF

}

kubeadm_init() {
	echo -e "${GREEN}**********************初始化k8s集群***********************${RESET_COLOR}"
	kubeadm init --config "${HOME}/kubeadm-config.yaml"

	# 配置k8s命令补全
	tee "${PROFILE_ETC}/k8s.sh" <<-EOF
		source <(kubectl completion bash) 
		source <(kubeadm completion bash)
		source <(crictl completion bash)
	EOF

	source "${PROFILE_ETC}/k8s.sh"

	# 配置KUBECONFIG
	mkdir -p "$HOME/.kube"
	sudo cp -i "${KUBE_CONFIG}" "$HOME/.kube/config"
	sudo chown $(id -u):$(id -g) "$HOME/.kube/config"

	# 去除master节点污点
	echo -e "${GREEN}*******************去除所有节点（包括master）污点*********************${RESET_COLOR}"
	kubectl taint nodes --all node-role.kubernetes.io/control-plane:NoSchedule-
}

# 安装calico
install_calico() {
	echo -e "${GREEN}***********************安装calico************************${RESET_COLOR}"
	helm repo add projectcalico https://projectcalico.docs.tigera.io/charts
	helm repo update
	helm install calico projectcalico/tigera-operator --namespace tigera-operator --create-namespace

	echo -e "${GREEN}**********************安装calico-cli*********************${RESET_COLOR}"
	curl -LO "${GITHUB}https://github.com/projectcalico/calico/releases/download/${CALICO_VERSION}/calicoctl-linux-${ARCH}"
	sudo install -o root -m 0755 "calicoctl-linux-${ARCH}" "${USR_BIN}/calicoctl" && rm -rf "calicoctl-linux-${ARCH}"
}

uninstall_calico() {
	echo -e "${GREEN}***********************卸载calico************************${RESET_COLOR}"
	# 卸载
	helm uninstall calico --namespace tigera-operator
	# 清理crd资源
	kubectl delete crd $(kubectl get crd | grep -E 'projectcalico\.org|tigera\.io' | awk '{print $1}')
	kubectl delete namespace tigera-operator # 如果存在
	rm -rf "${CNI_ETC}"/*calico* "${USR_BIN}/calicoctl"
}

# 安装cilium（需要内核4.8以上）
install_cilium() {
	echo -e "${GREEN}**********************安装cilium************************${RESET_COLOR}"
	# 安装添加Cilium仓库
	helm repo add cilium https://helm.cilium.io/
	helm repo update
	helm install cilium cilium/cilium --namespace kube-system --set operator.replicas=1 \
		--set ipam.operator.clusterPoolIPv4PodCIDRList=192.168.0.0/16

	echo -e "${GREEN}********************安装cilium-cli**********************${RESET_COLOR}"
	curl -L "${GITHUB}https://github.com/cilium/cilium-cli/releases/download/${CILIUM_CLI_VERSION}/cilium-linux-${ARCH}.tar.gz" | tar Czx "${USR_BIN}"

	# 安装命令补全
	echo 'source <(cilium completion bash)' >>"${PROFILE_ETC}/cilium.sh" && source "${PROFILE_ETC}/cilium.sh"
}

uninstall_cilium() {
	echo -e "${GREEN}**********************卸载cilium*************************${RESET_COLOR}"
	helm uninstall cilium -n kube-system
	kubectl delete crd $(kubectl get crd | grep 'cilium.io' | awk '{print $1}')
	rm -rf "${CNI_ETC}/05-cilium.conflist" "${USR_BIN}/cilium" "${PROFILE_ETC}/cilium.sh"
	mv "${CNI_ETC}/10-containerd-net.conflist.cilium_bak" "${CNI_ETC}/10-containerd-net.conflist"
	mv "${CNI_ETC}/99-loopback.conf.cilium_bak" "${CNI_ETC}/99-loopback.conf"
}

# 安装nerdctl
install_nerdctl() {
	echo -e "${GREEN}***********************安装nerdctl***********************${RESET_COLOR}"
	curl -L "${GITHUB}https://github.com/containerd/nerdctl/releases/download/v${NERDCTL_VERSION}/nerdctl-${NERDCTL_VERSION}-linux-${ARCH}.tar.gz" | tar Czx ${USR_BIN}
	# 生成补全规则文件
	echo 'source <(nerdctl completion bash)' >>"${PROFILE_ETC}/nerdctl.sh" && source ${PROFILE_ETC}/nerdctl.sh
	# 设置默认k8s默认空间为k8s.io而不是default
	mkdir -p /etc/nerdctl
	# 默认使用 Kubernetes 的命名空间
	echo 'namespace = "k8s.io"' >/etc/nerdctl/nerdctl.toml

	install_buildkit
}

uninstall_nerdctl() {
	uninstall_buildkit
	echo -e "${GREEN}***********************卸载nerdctl***********************${RESET_COLOR}"
	rm -rf /etc/nerdctl "${PROFILE_ETC}/nerdctl.sh" "${USR_BIN}/nerdctl"
}

# 安装buildkit
install_buildkit() {
	echo -e "${GREEN}*********************安装buildkit************************${RESET_COLOR}"
	curl -L "${GITHUB}https://github.com/moby/buildkit/releases/download/${BUILDKIT_VERSION}/buildkit-${BUILDKIT_VERSION}.linux-${ARCH}.tar.gz" | tar Czx "${USR}"

	# 配置systemd文件
	tee "${SYSTEMD_SERVICE}/buildkitd.service" <<-EOF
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
	systemctl stop buildkitd
	rm -rf "${SYSTEMD_SERVICE}/buildkitd.service" "${USR_BIN}/build*"
	systemctl daemon-reload && systemctl reset-failed
}

uninstall_k8s() {
	echo -e "${GREEN}***********************卸载k8s集群***********************${RESET_COLOR}"
	crictl rmi -a
	kubeadm reset -f
	ipvsadm --clear

	echo -e "${GREEN}********************清理其余二进制组件********************${RESET_COLOR}"
	# 卸载删除
	systemctl stop containerd
	systemctl stop kubelet
	systemctl stop buildkitd

	rm -rf "${USR_BIN}"/{kubeadm,kubectl,kubelet,containerd*,crictl,ctr,helm,etcdctl,etcdutl} "${USR}"/sbin/runc \
		"${SYSTEMD_SERVICE}"/{containerd.service,kubelet.service,kubelet.service.d} \
		/etc/{cni,containerd,crictl.yaml} /var/lib/etcd /run/containerd /opt/{cni,containerd/} \
		"${PROFILE_ETC}"/{k8s.sh,helm.sh,etcdctl.sh} "${HOME}"/{.kube,kubeadm-config.yaml}

	systemctl daemon-reload && systemctl reset-failed
}

install_common() {
	init
	install_soft
	modprobe_modules
	net_bridge_ip_forward
	ipvs_mode
	close_swap
	install_containerd_runc
	install_cni
	install_cri-tools
	install_k8s_tools
}

init_phase() {
	install_common
	install_etcd-cli
	kubeadm_config
}

install_k8s() {
	init_phase
	kubeadm_init
	install_helm
	install_cilium
}

join_common() {
	for new_ip in $1; do
		if [ ! -f "${HOME}/.ssh/id_rsa.pub" ]; then
			ssh-keygen -t rsa -N "" -f "${HOME}/.ssh/id_rsa"
		fi
		ssh-copy-id -i "${HOME}/.ssh/id_rsa.pub" root@"${new_ip}"
		# 新master和worker主机执行命令
		ssh root@"${new_ip}" <<-'EOF'
			$2
		EOF

		if [ "$3" = "worker" ]; then
			echo -e "${BLUE}**********************worker节点${new_ip}已经加入*********************${RESET_COLOR}"
		elif [ "$3" = "master" ]; then
			# 新的master主机执行命令
			ssh root@"${new_ip}" <<-'EOF'
				mkdir -p \${HOME}/.kube
				sudo cp -i /etc/kubernetes/admin.conf \${HOME}/.kube/config
				sudo chown \$(id -u):\$(id -g) \${HOME}/.kube/config
				echo 'source <(kubectl completion bash)' >/etc/profile.d/k8s.sh
				echo 'source <(kubeadm completion bash)' >>/etc/profile.d/k8s.sh
				echo 'source <(crictl completion bash)' >>/etc/profile.d/k8s.sh
				source ${PROFILE_ETC}/k8s.sh
			EOF
			echo -e "${BLUE}**********************master节点${new_ip}已经加入*********************${RESET_COLOR}"
		else
			echo -e "${BLUE}*******************************未知类型节点***************************${RESET_COLOR}"
		fi
	done
}

join_worker() {
	install_common
	JOIN_WORKER_CMD=$(kubeadm token create --print-join-command)
	join_common "${WORKERS_IP[@]}" "${JOIN_WORKER_CMD}"
}

join_master() {
	CERT_KEY=$(kubeadm init phase upload-certs --upload-certs 2>/dev/null | tail -1)
	JOIN_MASTER_CMD="$(kubeadm token create --print-join-command) --control-plane --certificate-key ${CERT_KEY}"
	join_common "${MASTERS_IP[@]}" "${JOIN_MASTER_CMD}" "master"
}

main() {
	case "$1" in
	"install-k8s")
		install_k8s
		;;
	"init-phase")
		init_phase
		;;
	"join-master")
		join_master
		;;
	"join-worker")
		join_worker
		;;
	"install-nerdctl")
		install_nerdctl
		;;
	"uninstall-nerdctl")
		uninstall_nerdctl
		;;
	"install-cilium")
		install_cilium
		;;
	"install-calico")
		install_calico
		;;
	"uninstall-cilium")
		uninstall_cilium
		;;
	"uninstall-calico")
		uninstall_calico
		;;
	"uninstall")
		uninstall_nerdctl
		uninstall_cilium
		uninstall_calico
		uninstall_k8s
		;;
	*)
		echo "使用参数：install-k8s（网络插件默认安装cilium）、init-phase、join-master、join-worker、install-nerdctl、install-cilium、install-calico、uninstall、uninstall-cilium、uninstall-calico、uninstall-nerdctl"
		echo "离线安装包和安装脚本下载地址：https://cloud.189.cn/web/share?code=6NFJvur2ENJ3（访问码：gf5x）"
		# echo "升级centos 7的内核，请运行rpm/kernel/update-kernel.sh"
		;;
	esac
}

# 调用 main 方法并传递参数
main "$@"
