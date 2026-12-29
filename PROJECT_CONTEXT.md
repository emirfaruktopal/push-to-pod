# push-to-pod: Proje Bağlamı

## Amaç

GitHub'a gönderilen kodun otomatik derlenip Docker imajına dönüştüğü ve Argo CD ile üç düğümlü bir k3s kümesine dağıtıldığı bir DevOps portföy projesi. Küme, tek bir Linux bilgisayardaki KVM sanal makinelerinde çalışır.

## Durum

| Aşama | İş | Durum |
|---|---|---|
| 1 | libvirt ve üç VM | Tamamlandı |
| 2 | k3s kümesi | Tamamlandı |
| 3 | Go uygulaması ve Docker imajı | Tamamlandı |
| 4 | GitHub reposu, Actions, GHCR | Tamamlandı |
| 5 | Argo CD, probe'lar, Traefik Ingress | Tamamlandı |
| 6 | Uçtan uca güncelleme | Tamamlandı |
| 7 | Hatalı sürüm ve `git revert` ile rollback | Tamamlandı |
| 8 | Prometheus ve Grafana | Tamamlandı |
| 9 | README, mimari diyagram, ekran görüntüleri | Tamamlandı |

## Mevcut bileşenler

`infra/create-vms.sh`, Ubuntu 24.04 cloud image'dan üç VM oluşturur ve DHCP'nin verdiği IP'leri libvirt `default` ağında sabitler. Var olan VM'leri atlar, tekrar çalıştırılabilir.

| VM | vCPU | RAM | Disk | IP |
|---|---|---|---|---|
| k3s-cp-1 | 2 | 3 GB | 20 GB | 192.168.122.61 |
| k3s-worker-1 | 2 | 4 GB | 20 GB | 192.168.122.153 |
| k3s-worker-2 | 2 | 4 GB | 20 GB | 192.168.122.154 |

IP'ler bu kuruluma özgüdür. Betik başka bir makinede farklı adresler sabitler. SSH kullanıcısı `ubuntu`, giriş yalnızca anahtarladır.

`infra/install-k3s.sh <server-ip> <worker-ip>...`, k3s'i kontrol düzlemine kurar, worker'ları kümeye katar ve kubeconfig'i `~/.kube/config` dosyasına `600` izniyle yazar. Dosya zaten varsa dokunmaz. Katılım token'ı ekrana veya diske yazılmadan SSH stdin üzerinden aktarılır; k3s onu düğümde `k3s-agent.service.env` içinde saklar.

Traefik, CoreDNS, metrics-server ve local-path-provisioner k3s ile gelir. Traefik, 80 ve 443 portlarını üç düğümün IP'sinde de yayımlar.

`app/`, 8080 portunda çalışan Go servisidir. Tek doğrudan bağımlılığı `prometheus/client_golang`.

| Yol | Davranış |
|---|---|
| `/` | Sürümü ve pod adını gösteren sayfa |
| `/healthz` | Süreç yanıt verdiği sürece `200` |
| `/readyz` | Hazırken `200`, kapanırken `503` |
| `/metrics` | `app_build_info`, `http_request_duration_seconds` (yalnızca `/` istekleri), Go ve süreç metrikleri |

Sürüm, derleme sırasında `VERSION` build argümanıyla gömülür.

```bash
cd app && go vet ./... && go test -race ./...
docker build --build-arg VERSION=<sürüm> -t webapp:<sürüm> app
```

`.github/workflows/ci.yml`, `app/` veya workflow değişince çalışır. `test` işi `gofmt`, `go vet` ve `go test -race` çalıştırır. `image` işi yalnızca `main` push'larında imajı `ghcr.io/<sahip>/<repo>:<commit-sha>` olarak gönderir. `deploy` işi aynı etiketi `kustomize edit set image` ile `deploy/app/kustomization.yaml` dosyasına yazar ve `main`'e commit'ler. Bu commit CI'ı yeniden tetiklemez.

### GitOps

- `deploy/argocd/`: sürümü sabitlenmiş Argo CD `v3.6.7` kurulumu. Dex, ApplicationSet ve notifications kullanılmadığı için 0 kopyada.
- `deploy/application.yaml`: Argo CD'yi `main` dalındaki `deploy/app` dizinine bağlar. `prune` ve `selfHeal` açık.
- `deploy/app/`: uygulamanın Kustomize manifestleri. Çalışan sürümü `kustomization.yaml` içindeki `newTag` belirler.

Argo CD kendi kurulumunu ve `application.yaml` dosyasını yönetmez, bunlar elle uygulanır:

```bash
kubectl apply --server-side -k deploy/argocd
kubectl apply -f deploy/application.yaml
```

Argo CD arayüzü dışarı açılmaz: `kubectl -n argocd port-forward svc/argocd-server 8443:443`. Uygulama `http://push-to-pod.test` adresindedir. Bu ad, host'un `/etc/hosts` dosyasında bir düğüm IP'sine yönlendirilmelidir.

### İzleme

- `deploy/monitoring.yaml`: `kube-prometheus-stack` 96.11.2 chart'ını Argo CD ile kurar. Değerler dosyanın içindedir. Alertmanager kapalı, saklama süresi 3 gün, Prometheus diski 5 GB (`local-path`).
- `deploy/monitoring/`: uygulamanın `ServiceMonitor` kaydı ve Grafana panosu (`push-to-pod.json`).

Grafana parolası repoda yoktur. Yeni kümede, `monitoring.yaml` uygulanmadan önce oluşturulmalıdır:

```bash
kubectl create namespace monitoring
openssl rand -base64 24 | tr -d '\n' | kubectl -n monitoring create secret generic grafana-admin --from-literal=admin-user=admin --from-file=admin-password=/dev/stdin
kubectl apply -f deploy/monitoring.yaml
```

Arayüz dışarı açılmaz: `kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80`.

### Rollback

Son sürüm commit'ini (`deploy: release <sha>`) geri almak yeterlidir, imaj yeniden derlenmez:

```bash
git pull
git revert <sürüm-commit'i>
git push
```

Hatalı uygulama commit'i ayrıca geri alınmalıdır. Aksi halde `app/` altındaki bir sonraki değişiklik hatayı yeniden yayımlar.

### Host gereksinimleri

- `libvirtd.socket` etkin, kullanıcı `libvirt` grubunda, `kubectl` kurulu.
- Gelen ve yönlendirilen trafiği engelleyen ufw için gereken kurallar:

```bash
sudo ufw allow in on virbr0 to any port 67 proto udp comment 'libvirt DHCP'
sudo ufw allow in on virbr0 to 192.168.122.1 port 53 proto udp comment 'libvirt DNS'
sudo ufw allow in on virbr0 to 192.168.122.1 port 53 proto tcp comment 'libvirt DNS'
sudo ufw route allow in on virbr0 out on wlan0 from 192.168.122.0/24 comment 'libvirt NAT'
```

`wlan0`, internete çıkan arayüzdür. Host başka bir arayüzle bağlanırsa son kural o arayüz için de eklenmelidir.

## Teknik kararlar

- **k3d yerine KVM:** Düğümler gerçek işletim sistemi, çekirdek ve ağ yığınına sahip olsun diye.
- **k3s sürümü:** `v1.37.4+k3s1`, betikte sabit. Kontrol düzleminde `node-role.kubernetes.io/control-plane:NoSchedule` taint'i var, iş yükleri worker'larda çalışır. k3s sistem bileşenleri bu taint'i tolere eder ve kontrol düzleminde çalışabilir.
- **Secret şifreleme:** `--secrets-encryption` ile Secret'lar k3s veritabanında şifreli (AES-CBC) tutulur.
- **İmaj:** Çok aşamalı derleme, `distroless/static-debian13:nonroot` tabanı, UID 65532. Kabuk içermez, salt okunur dosya sistemi ve sıfır Linux capability ile çalışır. Dockerfile, host'ta `buildx` olmadığı için BuildKit'e özgü söz dizimi kullanmaz.
- **İstek sayısı:** Ayrı bir sayaç yok, histogramın `_count` serisi kullanılır.
- **İmaj etiketi:** Tam commit SHA'sı. `latest` yok, böylece her dağıtım tek bir commit'e karşılık gelir.
- **CI güvenliği:** Action'lar commit SHA'sına sabit, varsayılan yetki `contents: read`, `packages: write` yalnızca `image` işinde, `contents: write` yalnızca `deploy` işinde. Aynı daldaki çalışmalar `concurrency` ile sıraya girer.
- **Pull tabanlı dağıtım:** Küme NAT arkasında. GitHub Actions kümeye erişmez, Argo CD Git'i izler.
- **Kustomize ve Helm:** Uygulama için Kustomize, izleme için hazır Helm chart'ı.
- **Kesintisiz güncelleme:** `maxUnavailable: 0` ve 5 saniyelik `preStop` beklemesi.
- **Ingress yolu:** `Exact /`. `/metrics`, `/healthz` ve `/readyz` küme dışından erişilemez.
- **Secret yönetimi:** Repoya secret girmez. CI geçici `GITHUB_TOKEN` kullanır, Grafana parolası yalnızca kümede Secret olarak durur.

## Bilinen sınırlar

- Bildirim yok: chart'ın alarm kuralları Prometheus'ta görünür ama Alertmanager kapalı.
- k3s'in scheduler, controller-manager ve kube-proxy metrikleri toplanmaz.
- Uygulama yanıtları çoğunlukla en küçük histogram aralığının (0,1 ms) altında. Bu düzeydeki p50 ve p95 değerleri tahminidir.
- Hata oranı yalnızca pod'a ulaşan istekleri kapsar.
- Argo CD Git'i belirli aralıklarla yoklar, webhook yok. Git commit'inden dağıtıma kadar 1 ile 6 dakika arası süreler gözlendi.
- Tek kontrol düzlemi ve tek fiziksel makine var, yüksek erişilebilirlik yok.
- Uygulama internete açılmayacak, TLS kapsam dışı.
- VM'ler host açılışında otomatik başlamaz: `virsh -c qemu:///system start <vm>`.
- Yeni oluşturulan bir VM, içinden ilk kez yeniden başlatıldığında kapanır (`virt-install` kurulum oturumu). `virsh start` sonrasında yeniden başlatma normal çalışır.

## Geliştirme geçmişi

### 2026-12-29: Mimari diyagram SVG oldu

- README'deki Mermaid diyagramı `assets/architecture.svg` ile değiştirildi. GitHub'ın Mermaid yerleşimi yatayda okunmayacak kadar küçük, dikeyde çok uzun çıkıyordu.
- Mimari değişirse SVG elle güncellenmelidir. Çizim 838 ve 560 piksel genişlikte kontrol edildi.

### 2026-12-29: Aşama 9, belgeler

- İngilizce `README.md`, banner, mimari diyagram, uygulama, CI, Argo CD ve Grafana ekran görüntüleri eklendi. Düzen, sahibin diğer repolarındaki README'lerle aynıdır.
- Lisans aynı repolarla uyumlu seçildi: kaynak kod MIT, belgeler ve görseller CC-BY-4.0.
- Toparlanma testi: üç VM aynı anda yeniden başlatıldı. Uygulama 38, tüm bileşenler 45 saniyede geri geldi.
- Pano tarayıcıda kontrol edildi, sekiz panelin tamamı veri gösteriyor.
- README'deki kurulum adımları temiz bir makinede baştan sona denenmedi.

### 2026-12-29: Aşama 8, izleme

- Prometheus ve Grafana Argo CD üzerinden kuruldu, uygulama panosu eklendi.
- Uygulamanın yanıt süresi histogramına 5 ms altı aralıklar eklendi (`1a8a1c5`). Eski aralıklarla tüm istekler ilk aralığa düşüyordu.
- Geçen kontroller: tüm Prometheus hedefleri `up` (iki uygulama pod'u, üç düğüm), panodaki dokuz sorgunun tamamı veri döndürdü, Grafana veri kaynağı bağlantısı, oturumsuz API isteğine `401`.
- Pano tarayıcıda görsel olarak kontrol edilmedi.
- Kurulum, yavaş imaj indirmeleri nedeniyle yaklaşık 11 dakika sürdü.

### 2026-12-29: Aşama 7, hatalı sürüm ve rollback

- Bilerek bozuk bir sürüm (`4481bf4`, yanlış port) yayımlandı. Birim testleri portu denetlemediği için CI geçti.
- Yeni pod readiness'i geçemedi, `maxUnavailable: 0` sayesinde iki eski pod çalışmayı sürdürdü.
- `121f356` ile sürüm commit'i geri alındı, Argo CD yaklaşık 3,5 dakika sonra `19677b9` sürümüne döndü. Ardından hatalı kod da geri alındı ve `379538f` yayına çıktı.
- 927 saniyelik testte Ingress'e atılan 9.249 isteğin tamamı `200` döndü, bozuk sürümden yanıt gelmedi.

### 2026-12-29: Aşama 6, uçtan uca güncelleme

- CI'a `deploy` işi eklendi. `kustomization.yaml`, sürüm commit'leri tek satırlık fark olsun diye `kustomize edit` biçimine getirildi.
- Tek bir `git push` ile `5880645` sürümünden `19677b9` sürümüne geçildi. Push'tan yeni sürümün ilk yanıtına kadar yaklaşık 2 dakika 10 saniye geçti.
- Kesinti testi: geçiş boyunca Ingress'e saniyede yaklaşık 10 istek atıldı, 1.729 isteğin tamamı `200` döndü. Tek ölçümdür.

### 2026-12-29: Aşama 5, Argo CD ve uygulama dağıtımı

- `deploy/` eklendi, Argo CD kuruldu ve repoya bağlandı. Uygulama iki worker'da birer pod ile çalışıyor.
- Geçen kontroller: `Synced/Healthy`, üç düğüm IP'sinden Ingress `200`, `/metrics` ve `/healthz` dışarıdan `404`, elle değiştirilen kopya sayısı ve silinen Service 3 saniyede geri geldi.
- Probe testi: bir pod'un süreci `SIGSTOP` ile donduruldu. Pod 15. saniyede trafikten çıktı, 61. saniyede yeniden başlamış ve hazırdı. İlk 15 saniyede 113 isteğin 8'i başarısız oldu (1 saniyelik istemci zaman aşımı).

### 2026-12-29: Repo adı

- Repo `k3s-gitops-platform` adından `push-to-pod` adına geçti. Yeni imaj yolu `ghcr.io/emirfaruktopal/push-to-pod`. Eski adla gönderilen imaj kullanılmıyor.

### 2026-12-29: Aşama 4, GitHub ve CI

- Repo yayımlandı: `github.com/emirfaruktopal/k3s-gitops-platform`. CI workflow'u eklendi, imaj GHCR'ye gönderildi.
- Boş repoya yapılan ilk push workflow'u tetiklemedi. `workflow_dispatch` eklendi, sonraki push normal çalıştı.
- Geçen kontroller: `shellcheck` (iki betik), gitleaks taraması, CI'da `test` ve `image` işleri, imaj manifest'ine GHCR'den oturumsuz erişim.
- İmaj henüz kümeye dağıtılmadı.

### 2026-12-29: Aşama 3, uygulama ve imaj

- `app/` altında Go servisi, testleri ve Dockerfile eklendi.
- Geçen kontroller: `gofmt`, `go vet`, `go test -race` (4 test), imaj derlemesi (24 MB), kısıtlı konteynerde tüm yollar, `docker stop` ile çıkış kodu 0.
- İmaj henüz bir registry'ye gönderilmedi ve kümede çalıştırılmadı.

### 2026-12-29: Aşama 2, k3s kümesi

- `infra/install-k3s.sh` eklendi, bir kontrol düzlemi ve iki worker'dan oluşan küme kuruldu.
- Geçen kontroller: üç düğüm `Ready`, taint etkin, Secret şifreleme açık, dört deneme pod'u worker'lara 2-2 dağıldı, düğümler arası pod trafiği, servis ve dış DNS, üç düğüm IP'sinden Traefik Ingress (`200`).
- Deneme kaynakları testten sonra silindi.
- Çalıştırılmayan kontroller: kümenin VM yeniden başlatması sonrası toparlanması, betiğin kurulu kümede tekrar çalıştırılması, `shellcheck`.

### 2026-12-29: Aşama 1, sanal makineler

- `infra/create-vms.sh` eklendi, üç VM oluşturuldu ve IP'leri sabitlendi.
- VM'ler ilk denemede IP alamadı. ufw'nin DHCP isteklerini engellediği, kural eklenince kiraların gelmesiyle doğrulandı.
- Betikteki `virsh | grep -q` kalıbı `pipefail` altında SIGPIPE nedeniyle yanlış sonuç veriyordu, düzeltildi.
- Geçen kontroller: üç VM'e SSH, VM'ler arası ping, DNS ve HTTPS erişimi, NTP, cloud-init, betiğin tekrar çalıştırılması, yeniden başlatma sonrası aynı IP ile SSH ve HTTPS.
- Çalıştırılmayan kontrol: `shellcheck`, host'ta kurulu değil. Yalnızca `bash -n` kullanıldı.
