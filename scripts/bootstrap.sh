curl -sSf https://get.k0s.sh | sudo sh
sudo k0s install controller --single      # controller and worker on one node, no taints
sudo k0s start
sleep 30 && sudo k0s status
mkdir -p ~/.kube && sudo k0s kubeconfig admin > ~/.kube/config && chmod 600 ~/.kube/config
curl -LO "https://dl.k8s.io/release/$(curl -Ls https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
sudo install kubectl /usr/local/bin/ && rm kubectl
kubectl get nodes                          # one node, Ready
kubectl version                            # note it: week 3 needs 1.34.2+
sudo head -1 /etc/k0s/containerd.toml      # must print: # k0s_managed=true
ls /etc/k0s/containerd.d/                  # empty for now; the operator adds nvidia.toml
curl https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash