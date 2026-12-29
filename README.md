![push-to-pod banner](assets/push-to-pod-banner-2160x720.png)

# push-to-pod

A GitOps delivery pipeline that takes a Go web service from `git push` to a three-node k3s cluster.

`push-to-pod` builds, tests and publishes a container image with GitHub Actions, writes the new image tag back to Git, and lets Argo CD roll it out. The cluster runs on three KVM virtual machines on one Linux computer, one control plane and two workers, all created by scripts in this repository. GitHub never connects to the cluster: Argo CD pulls from Git, so it works behind NAT without open ports. Prometheus and Grafana collect metrics from the nodes and the application.

![Grafana dashboard of the application](assets/grafana.jpg)

## How It Works

```mermaid
flowchart TB
    dev([git push]) --> repo[(GitHub repository)]
    repo --> ci[GitHub Actions<br/>test, build]
    ci -->|image| ghcr[(GHCR)]
    ci -->|new image tag| repo

    subgraph k3s [k3s on three KVM machines]
        argo[Argo CD]
        subgraph workers [two workers]
            app[push-to-pod<br/>2 pods]
        end
        traefik[Traefik]
        prom[Prometheus] --> grafana[Grafana]
    end

    repo -->|polled| argo
    argo -->|sync| app
    ghcr -->|pull| app
    traefik --> app
    app -->|metrics| prom
    user([browser]) --> traefik
```

1. A push that changes `app/` starts the workflow in [`ci.yml`](.github/workflows/ci.yml): `gofmt`, `go vet` and `go test -race`.
2. The image is pushed to `ghcr.io/emirfaruktopal/push-to-pod` with the commit SHA as its tag. There is no `latest`.
3. The workflow commits that tag to [`deploy/app/kustomization.yaml`](deploy/app/kustomization.yaml).
4. Argo CD sees the commit and starts a rolling update. New pods get traffic only after their readiness probe passes.

![CI run with the test, image and deploy jobs](assets/ci.png)

![Argo CD resource tree of the application](assets/argocd.jpg)

## Requirements

| Needed on the host | Notes |
| :--- | :--- |
| Linux with KVM | Tested on CachyOS (Arch Linux) |
| 11 GB of memory for the machines | 3 GB for the control plane, 4 GB for each worker |
| Up to 60 GB of disk | Three 20 GB disks that grow as they are used |
| `libvirt`, `qemu`, `dnsmasq`, `virt-install` | `libvirtd.socket` enabled, your user in the `libvirt` group |
| `kubectl`, `ssh` | An `~/.ssh/id_ed25519` key without a passphrase, or one loaded in an agent |

## Installation

### Virtual machines

Download the Ubuntu 24.04 cloud image, verify it and create the machines:

```sh
git clone https://github.com/emirfaruktopal/push-to-pod.git
cd push-to-pod
curl -fO https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
curl -fsS https://cloud-images.ubuntu.com/noble/current/SHA256SUMS | sha256sum -c --ignore-missing
./infra/create-vms.sh noble-server-cloudimg-amd64.img
```

The script prints the name and address of each machine and reserves the addresses in libvirt. It skips machines that already exist.

If `ufw` is active, it blocks DHCP, DNS and forwarding for the machines. Allow them, with the interface that reaches the internet in place of `wlan0`:

```sh
sudo ufw allow in on virbr0 to any port 67 proto udp
sudo ufw allow in on virbr0 to 192.168.122.1 port 53
sudo ufw route allow in on virbr0 out on wlan0 from 192.168.122.0/24
```

### k3s

Pass the addresses from the previous step, the control plane first:

```sh
./infra/install-k3s.sh <control-plane-ip> <worker-ip> <worker-ip>
kubectl get nodes
```

The kubeconfig is written to `~/.kube/config`, unless that file already exists.

### Argo CD and the application

```sh
kubectl apply --server-side -k deploy/argocd
kubectl apply -f deploy/application.yaml
```

Point the host name at any node and open <http://push-to-pod.test>:

```sh
echo "<control-plane-ip> push-to-pod.test" | sudo tee -a /etc/hosts
```

![push-to-pod application page](assets/app.png)

### Monitoring

The Grafana password is generated once and stored only in the cluster:

```sh
kubectl create namespace monitoring
openssl rand -base64 24 | tr -d '\n' | kubectl -n monitoring create secret generic grafana-admin \
  --from-literal=admin-user=admin --from-file=admin-password=/dev/stdin
kubectl apply -f deploy/monitoring.yaml
```

### Using your own fork

Replace `emirfaruktopal/push-to-pod` in `deploy/` with your repository, and the author name in the `deploy` job of `ci.yml`.

## Features

- **Pull-based delivery:** Argo CD applies what is in `main`, removes what is no longer there, and reverts manual changes in the cluster.
- **Updates without downtime:** `maxUnavailable: 0`, readiness and liveness probes, and a short `preStop` pause so that Traefik stops sending requests before a pod closes.
- **Rollback with Git:** Reverting one commit restores the previous image. Nothing is rebuilt.
- **Small, restricted image:** A static binary on a distroless base, running as a non-root user with a read-only file system and no Linux capabilities.
- **No secrets in the repository:** CI uses the short-lived `GITHUB_TOKEN`, with write access only in the jobs that need it. Kubernetes Secrets are encrypted in the k3s datastore.
- **Monitoring:** Node and cluster dashboards from `kube-prometheus-stack`, and a dashboard for the application: request rate, response time, error ratio, memory, CPU and running version.
- **Private endpoints:** The Ingress serves only `/`. Metrics, probes, Argo CD and Grafana are not reachable from outside the cluster.

## Usage

```sh
git revert <release-commit> && git push                             # Roll back to the previous release
kubectl -n argocd get applications                                  # Sync and health status
kubectl -n push-to-pod get pods -o wide                             # Pods and their nodes
kubectl -n argocd port-forward svc/argocd-server 8443:443           # Argo CD at https://localhost:8443
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80   # Grafana at http://localhost:3000
```

Release commits are named `deploy: release <sha>`. After a rollback, revert the faulty change in `app/` too, or the next release brings it back.

The user name is `admin` for both interfaces. The passwords are in the cluster:

```sh
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

## Test Results

Each result is from one run on one laptop, with about 10 requests per second sent through the Ingress during the updates:

| Test | Result |
| :--- | :--- |
| Rolling update, from `git push` to the first response of the new version | 2 min 10 s, 1,729 of 1,729 requests answered with `200` |
| [Broken release](https://github.com/emirfaruktopal/push-to-pod/commit/4481bf4) that listens on the wrong port, then its rollback | The new pod never became ready; 9,249 of 9,249 requests answered with `200` |
| Rollback, from `git push` to the previous version | 3 min 37 s |
| Deployment scaled down and Service deleted by hand | Restored by Argo CD in 3 s |
| Application process frozen with `SIGSTOP` | Out of traffic after 15 s, restarted and ready after 61 s; 8 of 113 requests failed, all in the first 15 s |
| All three machines rebooted at once | Application back after 38 s, every component healthy after 45 s |

Argo CD polls Git, so the time from a commit to its rollout varies. Between 1 and 6 minutes were observed.

### Not included

- High availability: there is one control plane, and all machines share one computer
- Access from the internet, and TLS
- Alert notifications: the alert rules are visible in Prometheus, but Alertmanager is disabled

## Contributing

Contributions are welcome. Before opening a pull request, run:

```sh
cd app
gofmt -l .
go vet ./...
go test -race ./...
```

CI runs the same checks. Images are published only from `main`.

## License

* Source code: [MIT License](LICENSE)
* Documentation and visual assets (`README.md`, `assets/`): [Creative Commons Attribution 4.0 International (CC-BY-4.0)](LICENSE-CC-BY-4.0)
