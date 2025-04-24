package tool

import (
	"context"
	"fmt"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

func GetPods(client *kubernetes.Clientset) {
	pods, err := client.CoreV1().Pods("").List(context.TODO(), metav1.ListOptions{})
	if err != nil {
		panic(err.Error())
	}
	fmt.Printf("集群中共有 %d 个 Pod\n", len(pods.Items))

	for _, pod := range pods.Items {
		fmt.Printf("名称: %s, 命名空间: %s, 状态: %s, IP: %s\n",
			pod.Name, pod.Namespace, pod.Status.Phase, pod.Status.PodIP)
	}
}
