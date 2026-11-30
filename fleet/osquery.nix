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
  # Persist an identifier in the agent database. Neither the hostname nor the
  # hardware UUID is guaranteed to distinguish Windows from its WSL guest.
  "--host_identifier=instance"
  "--disable_extensions=true"
  "--disable_carver=true"
  "--carver_disable_function=true"
  # file exposes arbitrary path metadata; hash reads arbitrary files to
  # fingerprint them. Neither is needed for endpoint inventory.
  "--disable_tables=augeas,azure_instance_metadata,carves,curl,curl_certificate,device_file,device_hash,ec2_instance_metadata,ec2_instance_tags,file,file_events,hash,plist,process_envs,prometheus_metrics,wifi_scan,yara,yara_events,yara_file,ycloud_instance_metadata"
]
++ (if certsPath == null then [ ] else [ "--tls_server_certs=${certsPath}" ])
