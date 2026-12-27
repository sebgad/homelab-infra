
#!/bin/bash

# Exit immediately if any command exits with a non-zero status
set -e

# Get download link from user
echo "Suggested URL: https://cloud-images.ubuntu.com/bionic/current/bionic-server-cloudimg-amd64.img"
read -p "Enter the download link for the cloud image: " download_link

# Exit if no download link provided
if [ -z "$download_link" ]; then
    echo "Error: No download link provided. Exiting."
    exit 1
fi

# Get target directory from user
echo "Suggested directory: /var/lib/vz/template/iso"
read -p "Enter the target directory on proxmox: " target_dir

# Exit if no target directory provided
if [ -z "$target_dir" ]; then
    echo "Error: No target directory provided. Exiting."
    exit 1
fi

# Create target directory if it doesn't exist
if [ ! -d "$target_dir" ]; then
    echo "Creating directory: $target_dir"
    mkdir -p "$target_dir" || { echo "Error: Failed to create directory. Exiting."; exit 1; }
fi

# Get template ID from user
read -p "Enter the template ID (VM ID): " template_id

# Exit if no template ID provided
if [ -z "$template_id" ]; then
    echo "Error: No template ID provided. Exiting."
    exit 1
fi

# Validate template ID is numeric
if ! [[ "$template_id" =~ ^[0-9]+$ ]]; then
    echo "Error: Template ID must be numeric. Exiting."
    exit 1
fi

# download the image
wget -O "$target_dir/$(basename "$download_link")" "$download_link"

# Get MD5 checksum from user (optional)
read -p "Enter the MD5 checksum to verify the downloaded file (optional, press Enter to skip): " md5_checksum

# Verify MD5 checksum if provided
if [ -n "$md5_checksum" ]; then
    echo "Verifying MD5 checksum..."
    downloaded_file="$target_dir/$(basename "$download_link")"

    # Calculate MD5 and check
    actual_md5=$(md5sum "$downloaded_file" | awk '{print $1}')

    if [ "$actual_md5" = "$md5_checksum" ]; then
        echo "✓ MD5 checksum verified successfully!"
    else
        echo "✗ Error: MD5 checksum mismatch!"
        echo "  Expected: $md5_checksum"
        echo "  Actual:   $actual_md5"
        exit 1
    fi
fi

# create a new VM with VirtIO SCSI controller
qm create "$template_id" --memory 2048 --net0 virtio,bridge=vmbr0 --scsihw virtio-scsi-pci

# import the downloaded disk to the local-lvm storage, attaching it as a SCSI drive
# discard=on: without it, space freed inside the VM is never returned to the thin pool
qm set "$template_id" --scsi0 local-lvm:0,import-from="$target_dir/$(basename "$download_link")",discard=on

# add cloud-init drive
qm set "$template_id" --ide2 local-lvm:cloudinit

# set boot order to SCSI drive
qm set "$template_id" --boot order=scsi0

# set serial console
qm set "$template_id" --serial0 socket --vga serial0

# enable QEMU guest agent
qm set "$template_id" --agent enabled=1

# Create the cloud-init template
qm template "$template_id"

echo "Cloud image template created successfully with ID $template_id."
