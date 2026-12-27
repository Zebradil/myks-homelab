load("@ytt:struct", "struct")

# Everything the IANA special-purpose registry marks as not globally reachable, and multicast.
NOT_GLOBAL = [
  "0.0.0.0/8",
  "10.0.0.0/8",
  "100.64.0.0/10",
  "127.0.0.0/8",
  "169.254.0.0/16",
  "172.16.0.0/12",
  "192.0.0.0/24",
  "192.0.2.0/24",
  "192.168.0.0/16",
  "198.18.0.0/15",
  "198.51.100.0/24",
  "203.0.113.0/24",
  "224.0.0.0/4",
  "240.0.0.0/4",
]

# Egress rule of a NetworkPolicy: HTTPS to every globally reachable address.
def public_https():
  return {
    "to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": NOT_GLOBAL}}],
    "ports": [{"port": 443, "protocol": "TCP"}],
  }
end

network = struct.make(public_https=public_https)

# vim: set sw=2 ts=2 et:
