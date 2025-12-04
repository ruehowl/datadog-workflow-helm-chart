#!/bin/bash

# Simple Datadog Workflow Downloader
# Downloads a specific workflow from Datadog by ID and converts it to YAML

set -e

# Check if workflow ID is provided
if [[ -z "${1:-}" ]]; then
    echo "Usage: $0 <workflow-id>"
    echo "Example: $0 1b6b2de1-2fef-42cf-ab42-b3e8f3b05533"
    exit 1
fi

WORKFLOW_ID="$1"

# Check dependencies
for cmd in curl jq yq; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "Error: $cmd is required. Install with: brew install $cmd"
        exit 1
    fi
done

# Check API keys
if [[ -z "${DD_API_KEY:-}" ]] || [[ -z "${DD_APP_KEY:-}" ]]; then
    echo "Error: Set DD_API_KEY and DD_APP_KEY environment variables"
    exit 1
fi

echo "Downloading workflow ID: $WORKFLOW_ID"

# Download workflow details and get the name
workflow_data=$(curl -s -H "DD-API-KEY: ${DD_API_KEY}" -H "DD-APPLICATION-KEY: ${DD_APP_KEY}" \
    "https://api.datadoghq.com/api/v2/workflows/${WORKFLOW_ID}")

# Extract workflow name
name=$(echo "$workflow_data" | jq -r '.data.attributes.name')

if [[ "$name" == "null" ]] || [[ -z "$name" ]]; then
    echo "Error: Workflow not found or invalid ID"
    exit 1
fi

# Download workflow permissions
echo "Fetching workflow permissions..."
permissions_data=$(curl -s -H "DD-API-KEY: ${DD_API_KEY}" -H "DD-APPLICATION-KEY: ${DD_APP_KEY}" \
    "https://api.datadoghq.com/api/v2/restriction_policy/workflow:${WORKFLOW_ID}")

# Handle forward slashes as directory separators, sanitize other chars
dir_path=$(echo "$name" | sed 's/[^a-zA-Z0-9._\/-]/_/g')
safe_name=$(echo "$name" | sed 's/[^a-zA-Z0-9._-]/_/g')

echo "Workflow name: $name"
echo "Saving to: datadog-workflows/${dir_path}/workflow.yaml"

# Create directory
mkdir -p "datadog-workflows/${dir_path}"

# Process workflow data and extract permissions
echo "Processing workflow data and permissions..."

# Extract base workflow data (excluding timestamps)
base_workflow=$(echo "$workflow_data" | jq '.data | {id} + (.attributes | del(.createdAt, .updatedAt))')

# Process permissions data to match the expected format
permissions_formatted=""
if [[ "$permissions_data" != "null" ]] && echo "$permissions_data" | jq -e '.data' > /dev/null 2>&1; then
    echo "Formatting permissions..."
    
    permissions_formatted=$(echo "$permissions_data" | jq -r '
        .data.attributes.bindings // [] |
        map({
            relation: .relation,
            principals: .principals
        }) |
        if length > 0 then . else empty end
    ')
fi

# Combine workflow data with permissions
if [[ -n "$permissions_formatted" ]] && [[ "$permissions_formatted" != "null" ]]; then
    echo "Adding permissions to workflow..."
    combined_data=$(echo "$base_workflow" | jq --argjson perms "$permissions_formatted" '. + {permissions: $perms}')
else
    echo "No permissions found or permissions API returned empty data"
    combined_data="$base_workflow"
fi

# Convert to YAML and add principal name comments
temp_yaml=$(echo "$combined_data" | yq eval -P)

# Add comments for principal names using a more compatible approach
if echo "$permissions_data" | jq -e '.included' > /dev/null 2>&1; then
    echo "Adding principal name comments..."
    
    # Create a temporary file with principal mappings
    temp_mappings=$(mktemp)
    echo "$permissions_data" | jq -r '
        .included // [] |
        map(select(.type == "user" or .type == "team" or .type == "org")) |
        .[] | [.id, .attributes.name] | @tsv
    ' > "$temp_mappings"
    
    # Process each mapping and add comments
    while IFS=$'\t' read -r principal_id principal_name; do
        if [[ -n "$principal_id" && -n "$principal_name" ]]; then
            # Escape special characters for sed
            escaped_id=$(printf '%s\n' "$principal_id" | sed 's/[[\.*^$()+?{|]/\\&/g')
            escaped_name=$(printf '%s\n' "$principal_name" | sed 's/[[\.*^$()+?{|]/\\&/g')
            temp_yaml=$(echo "$temp_yaml" | sed "s/- ${escaped_id}/- ${escaped_id} # ${escaped_name}/g")
        fi
    done < "$temp_mappings"
    
    # Clean up temporary file
    rm -f "$temp_mappings"
fi

# Extract scripts to separate files
scripts_dir="datadog-workflows/${dir_path}/scripts"

# Check if there are any scripts to extract
if echo "$combined_data" | jq -e '.spec.steps[] | select(.actionId == "com.datadoghq.datatransformation.func")' > /dev/null; then
    mkdir -p "$scripts_dir"
    
    script_count=0
    
    # Extract each script step individually
    echo "$combined_data" | jq -r '.spec.steps[] | select(.actionId == "com.datadoghq.datatransformation.func") | @base64' | while read -r step_data; do
        step=$(echo "$step_data" | base64 --decode)
        script_content=$(echo "$step" | jq -r '.parameters[] | select(.name == "script") | .value')
        
        if [[ -n "$script_content" && "$script_content" != "null" ]]; then
            ((script_count++))
            script_file="script-${script_count}.js"
            echo "$script_content" > "$scripts_dir/$script_file"
            echo "Extracted: $script_file"
        fi
    done
    
    echo "Note: Scripts extracted to $scripts_dir/"
    echo "You can manually replace script content with gomplate references like:"
    echo '  value: << file.Read "scripts/script-1.js" | indent 12 >>'
fi


echo "$temp_yaml" > "datadog-workflows/${dir_path}/workflow.yaml"

echo "Done! Workflow saved to datadog-workflows/${dir_path}/workflow.yaml"
if [[ $script_count -gt 0 ]]; then
    echo "Extracted $script_count script(s) to: datadog-workflows/${dir_path}/scripts/"
fi
