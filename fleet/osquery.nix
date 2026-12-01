# Stock osquery flags. The enroll secret itself never enters this declaration.
{
  secretPath,
  certsPath ? null,
}:
[
  "--tls_hostname=app-c094458d-90b4-49ea-91ba-c51d18de92ce.cleverapps.io"
  "--enroll_secret_path=${secretPath}"
  "--enroll_tls_endpoint=/api/v1/osquery/enroll"
  "--config_plugin=tls"
  "--config_tls_endpoint=/api/v1/osquery/config"
  "--config_refresh=60"
  "--logger_plugin=tls"
  "--logger_tls_endpoint=/api/v1/osquery/log"
  "--disable_distributed=false"
  "--distributed_plugin=tls"
  "--distributed_tls_read_endpoint=/api/v1/osquery/distributed/read"
  "--distributed_tls_write_endpoint=/api/v1/osquery/distributed/write"
  # Fleet's recommended identifier: stable across database resets and in-place
  # rebuilds. A host without a usable hardware UUID (WSL2) stores a random one.
  "--host_identifier=uuid"
  "--disable_extensions=true"
  "--disable_carver=true"
  "--carver_disable_function=true"
  # hash and the content-reading tables stay off. file returns metadata only,
  # and Fleet's software inventory queries depend on it. Command history,
  # script content, event logs and container environments (which carry CI
  # secrets) stay off too, with process_envs.
  "--disable_tables=augeas,azure_instance_metadata,carves,curl,curl_certificate,device_file,device_hash,docker_container_envs,docker_container_processes,docker_containers,ec2_instance_metadata,ec2_instance_tags,file_events,hash,plist,powershell_events,process_envs,prometheus_metrics,shell_history,wifi_scan,windows_eventlog,yara,yara_events,yara_file,ycloud_instance_metadata"
]
++ (if certsPath == null then [ ] else [ "--tls_server_certs=${certsPath}" ])
