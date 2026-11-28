# The hostname from topf's node list (talos-vm-on-proxmox/patches/hostname.yaml, as a template).
apiVersion: v1alpha1
kind: HostnameConfig
auto: "off"
hostname: {{ .Node.Host }}
