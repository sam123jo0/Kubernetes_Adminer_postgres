# Adminer with PostgreSQL Helm Deployment

This repository contains Helm charts to deploy Adminer connected to a PostgreSQL database in Kubernetes.

## Prerequisites

- Kubernetes cluster
- Helm 3.x
- kubectl

## Deployment

1. Install PostgreSQL:

   ```bash
   helm install postgres ./postgres
   ```

2. Install Adminer (LoadBalancer-only):

   ```bash
   helm upgrade --install adminer ./adminer
   ```

## Accessing Adminer

Adminer is configured as `LoadBalancer` only and targets localhost via `loadBalancerIP: 127.0.0.1`.

Check the service:

```bash
kubectl get svc adminer -o wide
```

Open `http://localhost:8080` when `EXTERNAL-IP` is `127.0.0.1`.

If your local cluster does not honor `loadBalancerIP` (common on kind/k3d/minikube without LB controller), install/configure a load balancer controller for your cluster and keep `service.type=LoadBalancer`.

Adminer will be pre-configured to connect to the PostgreSQL server named "postgres".

Database: adminerdb
Username: postgres
Password: mypassword

## Customization

Edit the `values.yaml` files in each chart to customize configurations.

For PostgreSQL, you can change the password, database name, etc.

For Adminer, you can add more environment variables if needed.
