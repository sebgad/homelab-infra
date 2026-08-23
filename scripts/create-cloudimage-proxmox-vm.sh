#!/bin/bash

# Exit immediately if any command exits with a non-zero status
set -e

# Function to list all available storage
list_storage() {
    echo "=== Available Storage Devices ==="
    pvesm status | grep -E "^\w+" | grep -v "^Name" | awk '{print $1}' | nl
}

# Function to list all template VMs
list_templates() {
    echo "=== Available Template VMs ==="
    qm list | grep -E "^\s*[0-9]+" | awk '{print $1, $2}' | while read vm_id vm_name; do
        # Check if VM is a template using qm config
        if qm config "$vm_id" 2>/dev/null | grep -q "template: 1"; then
            echo "ID: $vm_id - Name: $vm_name"
        fi
    done
}

# Function to clone a template
clone_template() {
    local template_id=$1
    local new_vm_id=$2
    local new_vm_name=$3
    local cicustom_user=$4
    local cicustom_network=$5
    local storage=$6

    echo "Cloning template $template_id to VM ID $new_vm_id with name $new_vm_name..."
    if [ -n "$storage" ]; then
        qm clone "$template_id" "$new_vm_id" --name "$new_vm_name" --full --storage "$storage"
    else
        qm clone "$template_id" "$new_vm_id" --name "$new_vm_name" --full
    fi

    # Apply cicustom configuration if provided
    if [ -n "$cicustom_user" ] || [ -n "$cicustom_network" ]; then
        local cicustom_config=""
        [ -n "$cicustom_user" ] && cicustom_config="${cicustom_config}user=${cicustom_user}"
        [ -n "$cicustom_network" ] && cicustom_config="${cicustom_config}${cicustom_config:+,}network=${cicustom_network}"

        qm set "$new_vm_id" --cicustom "$cicustom_config"
    fi

    echo "✓ VM cloned successfully!"
}

# Main script
echo "=== Cloud Image VM Creator ==="
echo ""

# Display menu
echo "1. Clone an existing template"
echo "2. Exit"
read -p "Select an option (1 or 2): " menu_choice

if [ "$menu_choice" = "1" ]; then
    # List available templates
    echo ""
    list_templates
    echo ""

    # Get template ID from user
    read -p "Enter the template ID to clone: " template_id

    if [ -z "$template_id" ]; then
        echo "Error: No template ID provided. Exiting."
        exit 1
    fi

    # Validate template ID is numeric
    if ! [[ "$template_id" =~ ^[0-9]+$ ]]; then
        echo "Error: Template ID must be numeric. Exiting."
        exit 1
    fi

    # Check if template exists
    if ! qm status "$template_id" &>/dev/null; then
        echo "Error: Template with ID $template_id not found. Exiting."
        exit 1
    fi

    # Get new VM ID
    read -p "Enter the new VM ID: " new_vm_id

    if [ -z "$new_vm_id" ]; then
        echo "Error: No VM ID provided. Exiting."
        exit 1
    fi

    # Validate new VM ID is numeric
    if ! [[ "$new_vm_id" =~ ^[0-9]+$ ]]; then
        echo "Error: VM ID must be numeric. Exiting."
        exit 1
    fi

    # Check if new VM ID already exists
    if qm status "$new_vm_id" &>/dev/null; then
        echo "Error: VM with ID $new_vm_id already exists. Exiting."
        exit 1
    fi

    # Get new VM name
    read -p "Enter the new VM name: " new_vm_name

    if [ -z "$new_vm_name" ]; then
        echo "Error: No VM name provided. Exiting."
        exit 1
    fi

    # Get cicustom user configuration (optional)
    echo ""
    echo "Cloud-init custom configuration (optional, press Enter to skip):"
    read -p "  User config (e.g., local:snippets/cloud-init-user.yaml): " cicustom_user

    # Get cicustom network configuration (optional)
    read -p "  Network config (e.g., local:snippets/cloud-init-network.yaml): " cicustom_network

    # Get storage device
    echo ""
    list_storage
    echo ""
    read -p "Enter the storage device name (or press Enter to use Proxmox default): " storage

    # Clone the template
    clone_template "$template_id" "$new_vm_id" "$new_vm_name" "$cicustom_user" "$cicustom_network" "$storage"

elif [ "$menu_choice" = "2" ]; then
    echo "Exiting."
    exit 0
else
    echo "Error: Invalid option. Exiting."
    exit 1
fi
