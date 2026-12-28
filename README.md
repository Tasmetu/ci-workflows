# ci-workflows

Workflow réutilisable de vérification et de publication des images Docker
`ghcr.io/tasmetu/*` : images **slim** (Hadolint, hygiène Dockerfile, budget de
taille) et **conformes** (non-root, Trivy CRITICAL/HIGH, SBOM, provenance,
signature cosign keyless).

## Appel

Le workflow réutilisable vit dans
[`.github/workflows/docker-checks.yml`](.github/workflows/docker-checks.yml).
Les dépôts appelants l'épinglent par **SHA complet** :

```yaml
jobs:
  docker:
    permissions:
      contents: read
      packages: write
      id-token: write # uniquement si push: true
    uses: Tasmetu/ci-workflows/.github/workflows/docker-checks.yml@<SHA-40>
    with:
      image-name: ghcr.io/${{ github.repository_owner }}/mon-image
      dockerfile: Dockerfile
      context: .
      policy-file: .github/docker-policy.yml
      push: ${{ github.event_name != 'pull_request' && github.ref == 'refs/heads/main' }}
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
| `push` | `false` | Pousse et signe l'image après tous les contrôles. |
| `tags` | vide | Tags (sans préfixe image), un par ligne, requis si `push: true`. |
| `build-args` | vide | Arguments de build, un par ligne. |
| `platforms` | `linux/amd64` | Plateforme cible (une seule). |
| `test-command` | vide | Commande exécutée dans l'image construite avec le dépôt monté en lecture seule sur `/workspace`. |
| `upload-sarif` | `false` | Génère et téléverse un SARIF Trivy (nécessite GHAS). |

Sorties : `image` (nom minuscule) et `digest` (digest poussé, vide sans push).

### Ce qui est vérifié

1. **Hygiène des workflows** : `permissions` explicite au niveau du workflow,
   pas de `write-all`, pas de `pull_request_target`, actions et workflows
   réutilisables épinglés par SHA complet 40 hex.
2. **Slim structurel** : `.dockerignore` présent et non vide, Hadolint
   (`--failure-threshold warning`), images de base taguées et hors `:latest`,
   `USER` final numérique non-root, absence de caches de gestionnaires de
   paquets dans la stage finale.
3. **Budget de taille** : la taille non compressée de l'image
   (`docker image inspect .Size`) doit rester sous `max_size_mib`. Le fichier de
   politique est dans la PR : toute hausse du budget est donc visible et relue.
4. **Smoke runtime** : conteneur lancé avec l'utilisateur par défaut, root FS en
   lecture seule, `--cap-drop ALL`, `no-new-privileges`, sans réseau ; vérifie
   que l'uid effectif n'est pas 0 puis exécute `smoke_command`. Les `test_command`
   optionnels tournent dans les mêmes contraintes.
5. **Trivy** : vulnérabilités et secrets, `CRITICAL,HIGH`, `--ignore-unfixed`,
   bloquant avant tout push ; rapport tableau dans les logs et en artefact. Les
   exceptions assumées vivent dans `.trivyignore.yaml` à la racine du dépôt
   appelant (`id`, `paths`, `statement`, `expired_at`) : la date d'expiration
   force la revue des exceptions upstream non corrigées (dépendances npm
   embarquées par exemple).
6. **SBOM** : CycloneDX généré par Trivy et archivé en artefact sur chaque
   exécution.
7. **Publication** (si `push: true`) : buildx pousse l'image avec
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
# Plafond de la taille non compressée de l'image, en MiB.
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
```

Le workflow lit les clés `max_size_mib`, `hadolint_ignore`, `smoke_command`,
`smoke_tmpfs`, `forbidden_paths` et `test_network` ; `dockerfile` et `context`
sont passés comme entrées du workflow.

### Mettre à jour le workflow central

Les dépôts appelants épinglent le SHA du workflow. Après un changement ici :

```bash
git rev-parse HEAD
```

puis mettre à jour le `uses: Tasmetu/ci-workflows/.github/workflows/docker-checks.yml@<sha>`
dans les dépôts appelants. Le job `hygiene` vérifie que le SHA reste complet.
