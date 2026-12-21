resource "hcloud_server" "example_user_data" {
  name        = "example-user-data"
  server_type = "cx22"
  image       = "ubuntu-24.04"
  user_data   = file("cloud-init.yaml")
}

action "hcloud_server_rebuild" "example_user_data" {
  config {
    server_id = hcloud_server.example_user_data.id
    image     = "ubuntu-24.04"
    user_data = file("cloud-init.yaml")
  }
}
