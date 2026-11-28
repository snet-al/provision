#!/bin/bash

profile_deployment_server() {
  profile_basic
  run_docker
  run_portainer
  run_provision_servers_extension
}
