package main

import (
	clientSet "gitee.com/guxiaotu/k8s/client-set"
	"gitee.com/guxiaotu/k8s/tool"
	"k8s.io/client-go/kubernetes"
)

var client *kubernetes.Clientset

func init() {
	client = clientSet.GetClientset()
}

func main() {
	tool.GetPods(client)
}
