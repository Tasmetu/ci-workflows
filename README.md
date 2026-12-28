# ci-workflows

Workflow réutilisable de vérification et de publication des images Docker
`ghcr.io/tasmetu/*` : images **slim** (Hadolint, hygiène Dockerfile, budget de
taille) et **conformes** (non-root, Trivy CRITICAL/HIGH, SBOM, provenance,
signature cosign keyless).

## Appel

Deux workflows réutilisables, pour que les PR n'aient jamais de permission
d'écriture :

- [`.github/workflows/docker-checks.yml`](.github/workflows/docker-checks.yml) :
  checks seuls (`contents: read`), appelé sur PR ;
- [`.github/workflows/docker-publish.yml`](.github/workflows/docker-publish.yml) :
  appelle les checks puis pousse et signe l'image (`contents: read`,
  `packages: write`, `id-token: write`), appelé par les workflows de
  publication.

Les dépôts appelants les épinglent par **SHA complet** :

```yaml
# docker-ci.yml (PR)
jobs:
  docker:
    permissions:
      contents: read
    uses: Tasmetu/ci-workflows/.github/workflows/docker-checks.yml@<SHA-40>
    with:
      image-name: ghcr.io/${{ github.repository_owner }}/mon-image
      dockerfile: Dockerfile
      context: .
      policy-file: .github/docker-policy.yml

# publish.yml (push main / schedule / dispatch)
jobs:
  publish:
    permissions:
      contents: read
      packages: write
      id-token: write
    uses: Tasmetu/ci-workflows/.github/workflows/docker-publish.yml@<SHA-40>
    with:
      image-name: ghcr.io/${{ github.repository_owner }}/mon-image
      policy-file: .github/docker-policy.yml
      tags: |
        latest
        sha-${{ github.sha }}
```

### Entrées

| Entrée | Défaut | Rôle |
|---|---|---|
| `image-name` | requis | Nom complet de l'image (mis en minuscules par le workflow). |
| `dockerfile` | `Dockerfile` | Chemin du Dockerfile, relatif à la racine du dépôt appelant. |
| `context` | `.` | Contexte de build, relatif à la racine du dépôt appelant. |
| `policy-file` | `.github/docker-policy.yml` | Politique Docker du dépôt appelant. |
| `runs-on` | `k3s` | Runner des jobs Docker. |
| `hygiene-runs-on` | `k3s-lite` | Runner du job d'hygiène des workflows. |
| `build-args` | vide | Arguments de build, un par ligne. |
| `platforms` | `linux/amd64` | Plateforme cible (une seule). |
| `test-command` | vide | Commande exécutée dans l'image construite avec le dépôt monté en lecture seule sur `/workspace`. |
| `upload-sarif` | `false` | Génère et téléverse un SARIF Trivy (nécessite GHAS). |
| `tags` | requis pour `docker-publish.yml` | Tags (sans préfixe image), un par ligne. |

Sorties : `docker-checks.yml` expose `image` et `artifact` ; `docker-publish.yml`
expose `digest`.

Les runners auto-hébergés de l'organisation sont réservés aux dépôts privés :
un dépôt public (par exemple `openclaw-image` ou `actions-runner-image`) doit
passer `runs-on: ubuntu-latest` et `hygiene-runs-on: ubuntu-latest` pour éviter
que les jobs restent en file d'attente.

### Ce qui est vérifié

1. **Hygiène des workflows** : `permissions` explicite au niveau du workflow,
   pas de `write-all`, pas de `pull_request_target`, actions et workflows
   réutilisables épinglés par SHA complet 40 hex.
2. **Slim structurel** : `.dockerignore` présent et non vide, Hadolint
   (`--failure-threshold warning`), images de base taguées et hors `:latest`,
   `USER` final numérique non-root, absence de caches de gestionnaires de
   paquets dans la stage finale.
3. **Budget de taille** : la taille décompressée du rootfs final (export de
   l'image via `docker create` + `docker export`, sans les couches supprimées ni
   les stages de build) doit rester sous `max_size_mib`. Cette mesure est stable
   entre les moteurs Docker, y compris avec le containerd image store où
   `docker image inspect .Size` peut compter des couches de build. Le fichier de
   politique est dans la PR : toute hausse du budget est donc visible et relue.
4. **Smoke runtime** : conteneur lancé avec l'utilisateur par défaut, root FS en
   lecture seule, `--cap-drop ALL`, `no-new-privileges`, sans réseau ; vérifie
   que l'uid effectif n'est pas 0 puis exécute `smoke_command`. Les `test_command`
   optionnels tournent dans les mêmes contraintes.
5. **Trivy** : vulnérabilités et secrets, `CRITICAL,HIGH`, `--ignore-unfixed`,
   bloquant avant tout push ; rapport tableau dans les logs et en artefact. Le
   fichier `**/pip/_vendor/bom.cdx.json` est ignoré par défaut : c'est un SBOM
   embarqué par pip qui fait remonter un faux positif `setuptools` alors que la
   version installée est corrigée. Les exceptions assumées vivent dans
   `.trivyignore.yaml` à la racine du dépôt appelant (`id`, `paths`, `statement`,
   `expired_at`) ; pour les binaires tiers non reconstruits par nos soins (outils
   Go, npm embarqué), la politique peut lister `trivy_skip_dirs` et/ou
   `trivy_skip_files` (motif par ligne, séparés par des espaces).
6. **SBOM** : CycloneDX généré par Trivy et archivé en artefact sur chaque
   exécution.
7. **Publication** (`docker-publish.yml`) : buildx pousse l'image avec
   `sbom: true` et `provenance: mode=max`, puis cosign keyless signe le digest
   et atteste le SBOM CycloneDX.

GHAS étant désactivé sur les dépôts privés de l'organisation, il n'y a pas
d'onglet Security : les résultats sont dans les logs, les artefacts et le
résumé du job. `upload-sarif: true` active l'upload quand GHAS sera disponible.

### Pourquoi aucun `uses:` tiers

L'organisation applique `allowed_actions: selected` avec
`patterns_allowed: []` : seules les actions GitHub-owned/verified déjà utilisées
sont autorisées. Le workflow épingle donc `actions/*`, `docker/*` (vérifiées),
`github/codeql-action` par SHA complet, et télécharge Hadolint, Trivy et cosign
comme binaires avec version + SHA-256. Le workflow réutilisable lui-même doit
être autorisé dans `Tasmetu/org-config`
(`actions.allowed_actions_config.patterns_allowed`).

### Politique Docker d'un dépôt

`.github/docker-policy.yml` est un YAML volontairement plat, lu par le script
sans parseur externe :

```yaml
# Chemin relatif au dépôt, pour information (le workflow reçoit dockerfile/context).
dockerfile: Dockerfile
context: .
# Plafond de la taille décompressée du rootfs final, en MiB.
max_size_mib: 200
# Règles Hadolint ignorées, séparées par des espaces.
hadolint_ignore: DL3008 DL3013
# Commande de smoke exécutée dans le conteneur durci.
smoke_command: node --version
# Points de montage tmpfs pour le smoke (défaut : /tmp).
smoke_tmpfs: /tmp
# Optionnel : chemins interdits dans l'image finale (séparés par des espaces).
forbidden_paths: ""
# Optionnel : réseau des tests runtime (défaut : none).
test_network: none
# Optionnel : exclusions Trivy documentées pour des binaires tiers (espaces).
trivy_skip_dirs: ""
trivy_skip_files: ""
```

Sur les runners hébergés (`ubuntu-latest`), les jobs Docker libèrent d'abord les
SDK préinstallés (`.NET`, Android, GHC, CodeQL, Swift) pour que les images
volumineuses (plusieurs GiB) et le SBOM tiennent sur le disque du runner ; les
runners auto-hébergés ne sont pas concernés.

Le workflow lit les clés `max_size_mib`, `hadolint_ignore`, `smoke_command`,
`smoke_tmpfs`, `forbidden_paths`, `test_network`, `trivy_skip_dirs` et
`trivy_skip_files` ; `dockerfile` et `context` sont passés comme entrées du
workflow. `trivy_skip_dirs` / `trivy_skip_files` doivent rester exceptionnels et
commentés dans la politique du dépôt.

### Mettre à jour le workflow central

Les dépôts appelants épinglent le SHA du workflow. Après un changement ici :

```bash
git rev-parse HEAD
```

puis mettre à jour les `uses: Tasmetu/ci-workflows/.github/workflows/docker-{checks,publish}.yml@<sha>`
dans les dépôts appelants. Le job `hygiene` vérifie que le SHA reste complet.
