# Compilation & Déploiement de FlowServerRust

Pour compiler `FlowServerRust` rapidement, **utilise toujours ce Mac** (cross-compilation `aarch64-unknown-linux-musl` via `cargo zigbuild` ou Docker `--platform linux/arm64` sur le Mac) plutôt que de compiler directement sur la VM Freebox (`192.168.1.10`, 1,9 Go de RAM), puis transfère uniquement le binaire compilé sur la VM et redémarre le conteneur Docker.
