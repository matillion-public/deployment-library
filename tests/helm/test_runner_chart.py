#!/usr/bin/env python3
import yaml
import subprocess
import pytest
import os

class TestRunnerChart:
    @pytest.fixture
    def base_values(self):
        return {
            'cloudProvider': 'aws',
            'config': {
                'oauthClientId': 'test-client-id',
                'oauthClientSecret': 'test-client-secret'
            },
            'serviceAccount': {
                'roleArn': 'arn:aws:iam::123456789012:role/test-role'
            },
            'dpcAgent': {
                'dpcAgent': {
                    'env': {
                        'accountId': '12345',
                        'agentId': 'test-agent-id',
                        'matillionRegion': 'us1'
                    },
                    'image': {
                        'repository': 'nginx',
                        'tag': 'latest'
                    }
                }
            },
            'hpa': {
                'maxReplicas': 10,
                'metrics': {
                    'target': {
                        'averageValue': '50'
                    }
                }
            }
        }

    def helm_template(self, values, chart_path='runner/helm/runner'):
        """Helper to render Helm templates with given values"""
        import tempfile

        with tempfile.NamedTemporaryFile(mode='w', suffix='.yaml', delete=False) as f:
            yaml.dump(values, f)
            values_file = f.name

        try:
            result = subprocess.run([
                'helm', 'template', 'test-release', chart_path,
                '-f', values_file
            ], capture_output=True, text=True, check=True)

            # Parse YAML documents
            documents = list(yaml.safe_load_all(result.stdout))
            return [doc for doc in documents if doc is not None]
        finally:
            os.unlink(values_file)

    def find_document_by_kind(self, documents, kind, name=None):
        """Find a specific Kubernetes resource by kind and optionally name"""
        for doc in documents:
            if doc.get('kind') == kind:
                if name is None or doc.get('metadata', {}).get('name', '').endswith(name):
                    return doc
        return None

    def _pod_sysctls(self, values):
        """Return the pod-level securityContext.sysctls list from the Deployment."""
        documents = self.helm_template(values)
        deployment = self.find_document_by_kind(documents, 'Deployment')
        assert deployment is not None, "Deployment not rendered"
        pod_spec = deployment['spec']['template']['spec']
        return pod_spec.get('securityContext', {}).get('sysctls') or []

    def test_tcp_keepalive_disabled_by_default(self, base_values):
        """TCP keepalive is opt-in: no keepalive sysctls unless explicitly enabled."""
        names = [s['name'] for s in self._pod_sysctls(base_values)]
        assert 'net.ipv4.tcp_keepalive_time' not in names
        assert 'net.ipv4.tcp_keepalive_intvl' not in names
        assert 'net.ipv4.tcp_keepalive_probes' not in names

    def test_tcp_keepalive_enabled_renders_sysctls(self, base_values):
        """Enabling the opt-in toggle renders the three keepalive sysctls."""
        values = dict(base_values)
        values['podSecurityContext'] = {
            'sysctls': [],
            'tcpKeepAlive': {
                'enabled': True,
                'keepaliveTime': 90,
                'keepaliveInterval': 15,
                'keepaliveProbes': 5,
            },
        }
        by_name = {s['name']: s['value'] for s in self._pod_sysctls(values)}
        assert by_name.get('net.ipv4.tcp_keepalive_time') == '90'
        assert by_name.get('net.ipv4.tcp_keepalive_intvl') == '15'
        assert by_name.get('net.ipv4.tcp_keepalive_probes') == '5'

    def test_security_context_omitted_when_both_disabled(self, base_values):
        """The pod-level securityContext must be omitted entirely when neither
        generic sysctls nor the keepalive toggle are set — an empty
        `securityContext: {}` (or a bare `sysctls:` key) is a needless diff from
        the pod's default and, on some admission controllers, a policy trip.
        Regression guard for the deployment.yaml guard condition."""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')
        assert deployment is not None, "Deployment not rendered"
        pod_spec = deployment['spec']['template']['spec']
        assert 'securityContext' not in pod_spec, (
            "securityContext should be omitted when no sysctls and keepalive is "
            f"disabled, got: {pod_spec.get('securityContext')!r}"
        )

    def test_security_context_rendered_for_generic_sysctls_only(self, base_values):
        """A generic sysctl (keepalive still disabled) renders securityContext
        with just that sysctl — the two guard operands are independent."""
        values = dict(base_values)
        values['podSecurityContext'] = {
            'sysctls': [{'name': 'net.core.somaxconn', 'value': '1024'}],
        }
        by_name = {s['name']: s['value'] for s in self._pod_sysctls(values)}
        assert by_name.get('net.core.somaxconn') == '1024'
        assert 'net.ipv4.tcp_keepalive_time' not in by_name

    def test_deployment_has_main_container(self, base_values):
        """Test that deployment has the main runner container"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        assert deployment is not None
        containers = deployment['spec']['template']['spec']['containers']

        # Should have 1 container: main runner (no sidecar)
        assert len(containers) == 1

        main_container = containers[0]
        assert main_container['name'].endswith('-pods')
        assert main_container['image'] == 'nginx:latest'

    def test_application_image_tag_overrides_values_tag(self, base_values):
        """Test that applicationImageTag takes precedence over dpcAgent.dpcAgent.image.tag"""
        base_values['applicationImageTag'] = '12.258.0'
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert main_container['image'] == 'nginx:12.258.0'

    def test_digest_overrides_application_image_tag(self, base_values):
        """Test that dpcAgent.dpcAgent.image.digest takes precedence over applicationImageTag"""
        digest = 'sha256:' + 'a' * 64
        base_values['applicationImageTag'] = '12.258.0'
        base_values['dpcAgent']['dpcAgent']['image']['digest'] = digest
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert main_container['image'] == f'nginx@{digest}'
        assert '12.258.0' not in main_container['image']

    def test_empty_application_image_tag_uses_values_tag(self, base_values):
        """Test that an empty applicationImageTag falls through to dpcAgent.dpcAgent.image.tag"""
        base_values['applicationImageTag'] = ''
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert main_container['image'] == 'nginx:latest'

    def test_runner_exposes_metrics_port(self, base_values):
        """Test that the runner container exposes the metrics port directly"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert main_container['ports'][0]['containerPort'] == 8080
        assert main_container['ports'][0]['name'] == 'metrics'

    def test_prometheus_annotations(self, base_values):
        """Test Prometheus scraping annotations point to native actuator endpoint"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        annotations = deployment['spec']['template']['metadata']['annotations']
        assert annotations['prometheus.io/scrape'] == 'true'
        assert annotations['prometheus.io/port'] == '8080'
        assert annotations['prometheus.io/path'] == '/actuator/prometheus'

    def test_environment_variables(self, base_values):
        """Test that required environment variables are set"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        env_vars = {env['name']: env['value'] for env in main_container['env']}

        assert env_vars['ACCOUNT_ID'] == '12345'
        assert env_vars['AGENT_ID'] == 'test-agent-id'
        assert env_vars['MATILLION_REGION'] == 'us1'

    def test_replica_count(self, base_values):
        """Test replica count is configurable"""
        base_values['dpcAgent']['replicas'] = 3

        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        assert deployment['spec']['replicas'] == 3

    def test_image_pull_policy(self, base_values):
        """Default is 'Always' (CKV_K8S_15 — kubelet re-validates with the
        registry on every pod start, catches replaced upstream images and
        revoked pull perms). Previously hardcoded, but customers / test
        environments can now legitimately override via the values entry."""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert main_container['imagePullPolicy'] == 'Always'

    def test_image_pull_policy_override(self, base_values):
        """Verify the values override actually reaches the deployment (the
        regression-guard that was missing — previously the template read
        the default but ignored values.yaml entirely)."""
        base_values['dpcAgent']['dpcAgent']['imagePullPolicy'] = 'Never'
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert main_container['imagePullPolicy'] == 'Never'

    def test_proxy_and_location_placeholders_dont_leak(self, base_values):
        """The chart's <ProxyHttp> / <ExtensionLibraryLocation> placeholder
        strings used to land in the container verbatim, crashing the agent's
        Spring proxy parser and looping on S3 `Invalid bucket name` errors.
        Defaults are now empty strings; only non-empty overrides are passed."""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')
        env = deployment['spec']['template']['spec']['containers'][0].get('env', [])
        env_map = {e['name']: e.get('value', '') for e in env}

        for var in (
            'PROXY_HTTP', 'PROXY_HTTPS', 'PROXY_EXCLUDE',
            'CUSTOM_CERT_LOCATION', 'EXTENSION_LIBRARY_LOCATION',
            'EXTERNAL_DRIVER_LOCATION',
        ):
            # Must not be a literal placeholder; either absent or empty.
            value = env_map.get(var, '')
            assert '<' not in value and '>' not in value, (
                f'{var} still contains a placeholder string: {value!r}. '
                f'values.yaml defaults must be "" (or the env injection must be guarded).'
            )

    def test_service_account(self, base_values):
        """Test service account is properly referenced"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        service_account = deployment['spec']['template']['spec']['serviceAccountName']
        assert service_account.endswith('-sa')

    def test_labels_and_selectors(self, base_values):
        """Test that labels and selectors are consistent"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        # Check selector matches template labels
        selector_labels = deployment['spec']['selector']['matchLabels']
        template_labels = deployment['spec']['template']['metadata']['labels']

        for key, value in selector_labels.items():
            assert template_labels[key] == value

    def test_missing_required_values(self):
        """Test that missing required values result in placeholder values"""
        minimal_values = {'cloudProvider': 'aws'}

        documents = self.helm_template(minimal_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        # Should render but contain placeholder values indicating missing config
        main_container = deployment['spec']['template']['spec']['containers'][0]
        assert '<AgentImageRepository>' in main_container['image']
        assert '<AgentImageTag>' in main_container['image']

        # Environment variables should also contain placeholders
        env_vars = {env['name']: env['value'] for env in main_container['env']}
        assert env_vars['ACCOUNT_ID'] == '<MatillionAccountId>'
        assert env_vars['AGENT_ID'] == '<MatillionAgentId>'

    def test_hpa_configuration(self, base_values):
        """Test HPA is properly configured when enabled"""
        documents = self.helm_template(base_values)

        # Note: HPA might be in a separate template file
        # This test assumes HPA is included in the chart
        hpa = self.find_document_by_kind(documents, 'HorizontalPodAutoscaler')

        if hpa:  # Only test if HPA is present
            assert hpa['spec']['maxReplicas'] == 10
            assert 'scaleTargetRef' in hpa['spec']

    def test_config_secret_reference(self, base_values):
        """Test that config secret is properly referenced"""
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        main_container = deployment['spec']['template']['spec']['containers'][0]
        env_from = main_container.get('envFrom', [])

        secret_refs = [ref for ref in env_from if 'secretRef' in ref]
        assert len(secret_refs) == 1
        assert secret_refs[0]['secretRef']['name'].endswith('-config')

    def test_aws_local_credentials(self, base_values):
        """Test AWS local credentials configuration"""
        # Enable local AWS credentials
        base_values['aws'] = {
            'local': {
                'enabled': True,
                'region': 'us-west-2',
                'accessKeyId': 'AKIAEXAMPLE',
                'secretAccessKey': 'example-secret-key'
            }
        }

        documents = self.helm_template(base_values)

        # Check that AWS local secret is created
        secret = self.find_document_by_kind(documents, 'Secret', '-aws-local')
        assert secret is not None
        assert 'aws-region' in secret['data']
        assert 'aws-access-key-id' in secret['data']
        assert 'aws-secret-access-key' in secret['data']

        # Check that deployment references AWS credentials
        deployment = self.find_document_by_kind(documents, 'Deployment')
        main_container = deployment['spec']['template']['spec']['containers'][0]

        env_vars = {env['name']: env.get('valueFrom', {}).get('secretKeyRef', {}).get('key')
                   for env in main_container['env'] if env.get('valueFrom')}

        assert env_vars.get('AWS_REGION') == 'aws-region'
        assert env_vars.get('AWS_ACCESS_KEY_ID') == 'aws-access-key-id'
        assert env_vars.get('AWS_SECRET_ACCESS_KEY') == 'aws-secret-access-key'

    def test_aws_role_based_auth_without_local(self, base_values):
        """Test that role-based auth still works when local is disabled"""
        documents = self.helm_template(base_values)

        service_account = self.find_document_by_kind(documents, 'ServiceAccount')
        assert service_account is not None

        # Should have role ARN annotation when local is not enabled
        annotations = service_account.get('metadata', {}).get('annotations', {})
        assert 'eks.amazonaws.com/role-arn' in annotations
        assert annotations['eks.amazonaws.com/role-arn'] == 'arn:aws:iam::123456789012:role/test-role'

    def test_termination_grace_period(self, base_values):
        """Test that terminationGracePeriodSeconds is set from values"""
        base_values['dpcAgent']['dpcAgent']['gracePeriodSeconds'] = 43200

        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        pod_spec = deployment['spec']['template']['spec']
        assert 'terminationGracePeriodSeconds' in pod_spec, \
            "terminationGracePeriodSeconds must be set in the pod spec"
        assert pod_spec['terminationGracePeriodSeconds'] == 43200

    def test_termination_grace_period_custom_value(self, base_values):
        """Test that terminationGracePeriodSeconds respects custom values"""
        base_values['dpcAgent']['dpcAgent']['gracePeriodSeconds'] = 3600

        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')

        pod_spec = deployment['spec']['template']['spec']
        assert pod_spec['terminationGracePeriodSeconds'] == 3600

    def test_aws_local_credentials_no_role_arn(self, base_values):
        """Test that service account has no role ARN when using local credentials"""
        # Enable local AWS credentials
        base_values['aws'] = {
            'local': {
                'enabled': True,
                'region': 'us-west-2',
                'accessKeyId': 'AKIAEXAMPLE',
                'secretAccessKey': 'example-secret-key'
            }
        }

        documents = self.helm_template(base_values)

        service_account = self.find_document_by_kind(documents, 'ServiceAccount')
        assert service_account is not None

        # Should NOT have role ARN annotation when local is enabled
        annotations = service_account.get('metadata', {}).get('annotations', {})
        assert 'eks.amazonaws.com/role-arn' not in annotations

    def _main_container(self, values):
        documents = self.helm_template(values)
        deployment = self.find_document_by_kind(documents, 'Deployment')
        assert deployment is not None, "Deployment not rendered"
        return deployment['spec']['template']['spec']['containers'][0]

    def test_no_poststart_for_non_azure(self, base_values):
        """AWS (and by the same guard, GCP) never render the az-login postStart hook."""
        container = self._main_container(base_values)
        assert 'lifecycle' not in container

    def test_no_poststart_when_azure_workload_identity_disabled(self, base_values):
        """Azure without workload identity enabled (here, service principal auth)
        must not render the postStart hook either — it's WI-specific.

        The service principal has to be switched on for this to be a real
        configuration: since DPC-55764 the chart refuses to render an Azure
        deployment with no identity source at all."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {
            'workloadIdentity': {'enabled': False},
            'servicePrincipal': {
                'enabled': True,
                'clientId': 'sp-client',
                'clientSecret': 'sp-secret',
                'tenantId': 'sp-tenant',
            },
        }
        container = self._main_container(base_values)
        assert 'lifecycle' not in container

    def test_azure_workload_identity_poststart_login_via_sidecar(self, base_values):
        """postStart unsets AZURE_FEDERATED_TOKEN_FILE and points az at the proxy
        sidecar, so it uses ManagedIdentityCredential (no cached secret) rather
        than native federation, which never re-reads the token file after login."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {'workloadIdentity': {'enabled': True, 'clientId': 'agent-wi-client'}}
        script = self._main_container(base_values)['lifecycle']['postStart']['exec']['command'][2]
        assert 'env -u AZURE_FEDERATED_TOKEN_FILE' in script
        assert 'az login --identity' in script
        # Native federation must not be used - it's the stale-assertion path.
        assert '--federated-token' not in script
        # No endpoint override: proxy-init's iptables REDIRECT already sends the IMDS
        # call to the sidecar. Pinning a port here would silently break if the
        # proxy-sidecar-port annotation were ever set.
        assert 'AZURE_POD_IDENTITY_AUTHORITY_HOST' not in script
        assert 'localhost:' not in script
        # The hook must retry - it can outrace the proxy becoming reachable, and a
        # failed postStart kills the container.
        assert 'for i in 1 2 3' in script
        # Idempotency must be keyed on real session state, not a marker file under
        # /tmp: that's an emptyDir (pod-scoped) so it outlives a container restart,
        # while the session on the container layer does not - a stale marker would
        # skip the login and leave the pod permanently unauthenticated.
        assert 'az account show' in script
        assert '/tmp/' not in script

    def test_poststart_command_is_fully_timeout_bounded(self, base_values):
        """The whole hook must be under timeout, not just the login - postStart
        blocks container startup, and the guard can touch the identity endpoint."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {'workloadIdentity': {'enabled': True, 'clientId': 'agent-wi-client'}}
        script = self._main_container(base_values)['lifecycle']['postStart']['exec']['command'][2]
        assert script.startswith('timeout '), script[:40]

    def test_inject_proxy_sidecar_annotation_present(self, base_values):
        """The sidecar is what serves the ManagedIdentityCredential token requests,
        so the annotation injecting it must stay - removing it breaks the login."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {'workloadIdentity': {'enabled': True, 'clientId': 'agent-wi-client'}}
        documents = self.helm_template(base_values)
        deployment = self.find_document_by_kind(documents, 'Deployment')
        pod_annotations = deployment['spec']['template']['metadata'].get('annotations', {})
        assert pod_annotations.get('azure.workload.identity/inject-proxy-sidecar') == 'true'


class TestScriptRunner:
    """Shared Script Runner (scriptRunner.*) — DPC-47328."""

    @pytest.fixture
    def base_values(self):
        return {
            'cloudProvider': 'aws',
            'config': {'oauthClientId': 'id', 'oauthClientSecret': 'secret'},
            'serviceAccount': {'roleArn': 'arn:aws:iam::123456789012:role/agent'},
            'dpcAgent': {
                'dpcAgent': {
                    'env': {
                        'accountId': '12345',
                        'agentId': 'test-agent-id',
                        'matillionRegion': 'us1',
                        'extensionLibraryLocation': 's3://my-libs',
                    },
                    'image': {'repository': 'nginx', 'tag': 'latest'},
                }
            },
            'hpa': {'maxReplicas': 10, 'metrics': {'target': {'averageValue': '50'}}},
        }

    def enabled_values(self, base_values, **overrides):
        v = dict(base_values)
        v['scriptRunner'] = {
            'enabled': True,
            'image': {'repository': 'docker.io/brbajematillion/maia-script-runner', 'tag': 'current'},
            'authorizedKeys': 'ssh-ed25519 AAAATESTKEY agent@matillion',
            'privateKey': 'PRIVATE-KEY-MATERIAL',
            'serviceAccount': {'roleArn': 'arn:aws:iam::123456789012:role/runner'},
        }
        v['scriptRunner'].update(overrides)
        return v

    # reuse TestRunnerChart's render + lookup helpers
    helm_template = TestRunnerChart.helm_template
    find_document_by_kind = TestRunnerChart.find_document_by_kind

    def _runner_docs(self, documents):
        """Resources whose name carries the `script-runner` marker. Distinguishes the
        script-runner Deployment / Service / etc. from the agent's (now also called
        `matillion-runner` post-PR-#80-rename) Deployment / Service / etc."""
        return [d for d in documents
                if 'script-runner' in d.get('metadata', {}).get('name', '')]

    def test_disabled_by_default_renders_no_runner_resources(self, base_values):
        """With scriptRunner absent/disabled, no script-runner resources are rendered."""
        documents = self.helm_template(base_values)
        assert self._runner_docs(documents) == []

    def test_enabled_renders_all_five_resources(self, base_values):
        """enabled: true renders Deployment / Service / Secret / NetworkPolicy / ServiceAccount."""
        documents = self.helm_template(self.enabled_values(base_values))
        kinds = {d['kind'] for d in self._runner_docs(documents)}
        assert kinds == {'Deployment', 'Service', 'Secret', 'NetworkPolicy', 'ServiceAccount'}

    def test_runner_service_publishes_2222(self, base_values):
        """Service publishes 2222 (not the privileged :22) so the agent dials the
        same port everywhere — Service, container, and the deploy NOTES agree."""
        documents = self.helm_template(self.enabled_values(base_values))
        svc = next(d for d in self._runner_docs(documents) if d['kind'] == 'Service')
        port = svc['spec']['ports'][0]
        assert port['port'] == 2222
        assert port['targetPort'] == 'ssh'

    def test_runner_deployment_shape(self, base_values):
        """Runner: 2 replicas, RollingUpdate maxUnavailable 0, :22, size-mapped resources, securityContext."""
        documents = self.helm_template(self.enabled_values(base_values))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        assert dep['spec']['replicas'] == 2
        assert dep['spec']['strategy']['rollingUpdate']['maxUnavailable'] == 0
        # Consistency with the other new resources — namespace metadata present.
        assert dep['metadata']['namespace'] == 'default'
        container = dep['spec']['template']['spec']['containers'][0]
        # Runner listens on the non-privileged port 2222 (the image runs as the
        # mtln user end-to-end). The Service publishes the same 2222 and routes
        # to the named `ssh` port, so the agent dials 2222 everywhere — Service,
        # container, and the deploy NOTES all agree.
        assert container['ports'][0]['containerPort'] == 2222
        # securityContext: defence-in-depth — non-root, no privilege escalation,
        # ALL Linux capabilities dropped so a future image change (e.g. an
        # apt-get install of a setcap'd binary) can't reintroduce one without
        # a chart-level grant.
        sc = container['securityContext']
        assert sc['allowPrivilegeEscalation'] is False
        assert sc['runAsNonRoot'] is True
        assert sc['capabilities']['drop'] == ['ALL']
        # small size from the shared runnerSizes map
        assert container['resources']['requests']['cpu'] == '1'
        assert container['resources']['limits']['memory'] == '4Gi'
        env = {e['name']: e.get('value') for e in container['env']}
        assert env['CLOUD_PROVIDER'] == 'AWS'
        assert env['EXTENSION_LIBRARY_LOCATION'] == 's3://my-libs'

    def test_runner_image_pull_policy_default_and_override(self, base_values):
        """imagePullPolicy defaults to Always (early/interim image) and can be overridden."""
        documents = self.helm_template(self.enabled_values(base_values))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        assert dep['spec']['template']['spec']['containers'][0]['imagePullPolicy'] == 'Always'

        documents = self.helm_template(
            self.enabled_values(base_values, image={
                'repository': 'docker.io/brbajematillion/maia-script-runner',
                'tag': 'current',
                'pullPolicy': 'IfNotPresent',
            })
        )
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        assert dep['spec']['template']['spec']['containers'][0]['imagePullPolicy'] == 'IfNotPresent'

    def test_runner_size_override(self, base_values):
        """scriptRunner.size selects from the shared t-shirt map independently of the agent."""
        documents = self.helm_template(self.enabled_values(base_values, size='large'))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        res = dep['spec']['template']['spec']['containers'][0]['resources']
        assert res['requests']['cpu'] == '4'
        assert res['limits']['memory'] == '16Gi'

    def test_runner_secret_projects_only_public_key_to_pod(self, base_values):
        """Secret holds both keys; the pod mounts only the public authorized_keys."""
        documents = self.helm_template(self.enabled_values(base_values))
        secret = next(d for d in self._runner_docs(documents) if d['kind'] == 'Secret')
        assert set(secret['stringData'].keys()) == {'runner_authorized_keys', 'agent_private_key'}
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        vol = next(v for v in dep['spec']['template']['spec']['volumes'] if v['name'] == 'runner-keys')
        projected = [i['key'] for i in vol['secret']['items']]
        assert projected == ['runner_authorized_keys']  # private key never reaches the runner

    def test_runner_keys_not_mounted_over_run_secrets(self, base_values):
        """authorized_keys must NOT overlay /run/secrets (== /var/run/secrets).

        That path is where Kubernetes injects projected service-account tokens
        (AWS IRSA, Azure Workload Identity). A read-only secret volume there blocks
        the runtime from creating the token mountpoint and crash-loops the pod with
        "read-only file system" (DPC-50587). The image must be told the alternate
        path via RUNNER_AUTHORIZED_KEYS_FILE.
        """
        documents = self.helm_template(self.enabled_values(base_values))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        container = dep['spec']['template']['spec']['containers'][0]
        mount = next(m for m in container['volumeMounts'] if m['name'] == 'runner-keys')
        assert not mount['mountPath'].startswith('/run/secrets')
        assert not mount['mountPath'].startswith('/var/run/secrets')
        env = {e['name']: e.get('value') for e in container['env']}
        assert env['RUNNER_AUTHORIZED_KEYS_FILE'].startswith(mount['mountPath'] + '/')

    def test_agent_gets_runner_host_when_enabled(self, base_values):
        """Agent container gets MTLN_SCRIPT_RUNNER_HOST pointing at the runner service."""
        documents = self.helm_template(self.enabled_values(base_values))
        # Agent Deployment is named `<release>-matillion-runner-app` after the PR #80 rename;
        # the script-runner Deployment ends in `-script-runner`, so `-app` uniquely picks the agent.
        agent = self.find_document_by_kind(documents, 'Deployment', name='-app')
        env = {e['name']: e.get('value') for e in agent['spec']['template']['spec']['containers'][0]['env']}
        assert 'MTLN_SCRIPT_RUNNER_HOST' in env
        assert env['MTLN_SCRIPT_RUNNER_HOST'].endswith('-script-runner')

    def test_agent_has_no_runner_host_when_disabled(self, base_values):
        documents = self.helm_template(base_values)
        agent = self.find_document_by_kind(documents, 'Deployment', name='-app')
        env = {e['name'] for e in agent['spec']['template']['spec']['containers'][0]['env']}
        assert 'MTLN_SCRIPT_RUNNER_HOST' not in env

    def test_agent_netpol_allows_ssh_egress_when_enabled(self, base_values):
        """Agent NetworkPolicy gains a :2222 egress rule to the runner when enabled."""
        documents = self.helm_template(self.enabled_values(base_values))
        # Pick the agent NetworkPolicy (its name doesn't contain `script-runner`).
        agent_np = next(
            d for d in documents
            if d.get('kind') == 'NetworkPolicy'
            and 'script-runner' not in d.get('metadata', {}).get('name', '')
        )
        egress_ports = [p.get('port') for r in agent_np['spec']['egress'] for p in r.get('ports', [])]
        # Pod-level enforcement — match the runner's actual listen port (2222),
        # not the Service mapping.
        assert 2222 in egress_ports

    def test_runner_netpol_ingress_only_from_agent_on_2222(self, base_values):
        documents = self.helm_template(self.enabled_values(base_values))
        runner_np = next(d for d in self._runner_docs(documents) if d['kind'] == 'NetworkPolicy')
        # The other ingress rule admits Prometheus on the metrics port only
        # (DPC-55687, covered in test_script_runner_scaling); SSH stays agent-only.
        ingress = [r for r in runner_np['spec']['ingress']
                   if any(p['port'] == 2222 for p in r['ports'])]
        assert len(ingress) == 1
        # NetworkPolicy enforces at the pod level — uses the runner's actual
        # listen port (2222), not the Service's external :22 mapping.
        assert ingress[0]['ports'][0]['port'] == 2222
        # Ingress selector must match the agent pods' actual `app` label,
        # otherwise the policy selects nothing and silently fails open
        # (DPC-49793). Tie the assertion to the rendered agent Deployment
        # rather than a hard-coded suffix so this regresses if either drifts.
        selector = ingress[0]['from'][0]['podSelector']['matchLabels']
        agent = self.find_document_by_kind(documents, 'Deployment', name='-app')
        agent_pod_label = agent['spec']['template']['metadata']['labels']['app']
        assert selector['app'] == agent_pod_label

    def test_runner_tmp_volume_has_size_limit(self, base_values):
        """Runner /tmp emptyDir is capped so a runaway script can't exhaust node
        ephemeral storage (DPC-49794). Default 5Gi, overridable via tmpSizeLimit."""
        documents = self.helm_template(self.enabled_values(base_values))
        runner = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        tmp = next(v for v in runner['spec']['template']['spec']['volumes'] if v['name'] == 'tmp-volume')
        assert tmp['emptyDir']['sizeLimit'] == '5Gi'

    def test_runner_tmp_size_limit_override(self, base_values):
        values = self.enabled_values(base_values)
        values['scriptRunner']['tmpSizeLimit'] = '20Gi'
        documents = self.helm_template(values)
        runner = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        tmp = next(v for v in runner['spec']['template']['spec']['volumes'] if v['name'] == 'tmp-volume')
        assert tmp['emptyDir']['sizeLimit'] == '20Gi'

    def test_runner_has_tcp_liveness_probe_on_ssh_port(self, base_values):
        """Runner self-heals if sshd dies (DPC-49795 / destructive-test H8) — a TCP
        connect to the SSH listen port lets Kubernetes restart a wedged pod. The
        check is skipped while the image is draining (DPC-55687): it closes the
        listener mid-drain, and a failing probe would kill the scripts it's
        waiting for. Behaviour verified against the image in all three states
        (healthy, draining with a session open, sshd dead)."""
        documents = self.helm_template(self.enabled_values(base_values))
        runner = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        container = runner['spec']['template']['spec']['containers'][0]
        probe = container['livenessProbe']
        assert 'tcpSocket' not in probe
        assert probe['exec']['command'] == [
            '/bin/bash', '-c',
            '[ -e /run/sshd/draining ] || exec 3<>/dev/tcp/127.0.0.1/2222']
        # Anchor the defaults so accidental drift is caught.
        assert probe['initialDelaySeconds'] == 10
        assert probe['periodSeconds'] == 30
        assert probe['timeoutSeconds'] == 5
        assert probe['failureThreshold'] == 3

    def test_runner_serviceaccount_aws_role(self, base_values):
        documents = self.helm_template(self.enabled_values(base_values))
        sa = next(d for d in self._runner_docs(documents) if d['kind'] == 'ServiceAccount')
        assert sa['metadata']['annotations']['eks.amazonaws.com/role-arn'] == 'arn:aws:iam::123456789012:role/runner'

    def test_runner_serviceaccount_azure_workload_identity(self, base_values):
        """Runner SA carries the Azure WI client-id annotation on Azure deployments."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {'workloadIdentity': {'enabled': True, 'clientId': 'agent-wi-client'}}
        values = self.enabled_values(base_values)
        values['scriptRunner']['serviceAccount'] = {'clientId': 'runner-wi-client'}
        documents = self.helm_template(values)
        sa = next(d for d in self._runner_docs(documents) if d['kind'] == 'ServiceAccount')
        annotations = sa['metadata']['annotations']
        # Runner gets its own WI identity, distinct from the agent's.
        assert annotations['azure.workload.identity/client-id'] == 'runner-wi-client'
        # The SA also carries the workload-identity use label.
        assert sa['metadata']['labels']['azure.workload.identity/use'] == 'true'

    def test_runner_serviceaccount_gcp_workload_identity(self, base_values):
        """Runner SA carries the GCP WI gcp-service-account annotation on GCP deployments."""
        base_values['cloudProvider'] = 'gcp'
        base_values['gcp'] = {'workloadIdentity': {'enabled': True,
                                                   'serviceAccountEmail': 'agent-wi@p.iam.gserviceaccount.com'}}
        values = self.enabled_values(base_values)
        values['scriptRunner']['serviceAccount'] = {
            'serviceAccountEmail': 'runner-wi@p.iam.gserviceaccount.com'
        }
        documents = self.helm_template(values)
        sa = next(d for d in self._runner_docs(documents) if d['kind'] == 'ServiceAccount')
        annotations = sa['metadata']['annotations']
        assert annotations['iam.gke.io/gcp-service-account'] == 'runner-wi@p.iam.gserviceaccount.com'
        # GCP WI label distinguishes WI-bound SAs (parallels the agent's pattern).
        assert sa['metadata']['labels']['app.kubernetes.io/gcp-workload-identity'] == 'true'

    def _azure_wi_values(self, base_values, **overrides):
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {'workloadIdentity': {'enabled': True, 'clientId': 'agent-wi-client'}}
        values = self.enabled_values(base_values)
        values['scriptRunner']['serviceAccount'] = {'clientId': 'runner-wi-client'}
        values['azure']['workloadIdentity'].update(overrides)
        return values

    def test_runner_no_poststart_when_workload_identity_disabled(self, base_values):
        """Script-runner never renders the postStart hook outside Azure WI."""
        documents = self.helm_template(self.enabled_values(base_values))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        assert 'lifecycle' not in dep['spec']['template']['spec']['containers'][0]

    def test_runner_azure_workload_identity_poststart_login_via_sidecar(self, base_values):
        """Script-runner logs in the same way as the agent — via the proxy sidecar
        rather than native federation, which goes stale after the assertion expires."""
        documents = self.helm_template(self._azure_wi_values(base_values))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        script = dep['spec']['template']['spec']['containers'][0]['lifecycle']['postStart']['exec']['command'][2]
        assert 'env -u AZURE_FEDERATED_TOKEN_FILE' in script
        assert 'az login --identity' in script
        assert '--federated-token' not in script
        # See the agent-side test: no endpoint override, and the hook retries.
        assert 'AZURE_POD_IDENTITY_AUTHORITY_HOST' not in script
        assert 'for i in 1 2 3' in script
        # See the agent-side test: no /tmp marker file, guard on session state.
        assert 'az account show' in script
        assert '/tmp/' not in script

    def test_runner_inject_proxy_sidecar_annotation_present(self, base_values):
        """Same as the agent deployment — the sidecar serves the token requests,
        so the annotation injecting it must stay."""
        documents = self.helm_template(self._azure_wi_values(base_values))
        dep = next(d for d in self._runner_docs(documents) if d['kind'] == 'Deployment')
        pod_annotations = dep['spec']['template']['metadata'].get('annotations', {})
        assert pod_annotations.get('azure.workload.identity/inject-proxy-sidecar') == 'true'


class TestCloudIdentityGuard:
    """DPC-55764 — a deployment must never end up with no cloud identity at all.

    AWS has always enforced this (`serviceAccount.roleArn` is `required` unless
    `aws.local.enabled` names an alternative). GCP and Azure only checked their
    identity value inside the `workloadIdentity.enabled` branch, so turning the
    flag off skipped the check and installed a runner that could not reach the
    cloud — the 2026-08-28 GKE failure. Each provider now keeps exactly one
    sanctioned opt-out, and it has to be named.
    """

    @pytest.fixture
    def base_values(self):
        return {
            'cloudProvider': 'aws',
            'config': {'oauthClientId': 'id', 'oauthClientSecret': 'secret'},
            'serviceAccount': {'roleArn': 'arn:aws:iam::123456789012:role/agent'},
            'dpcAgent': {
                'dpcAgent': {
                    'env': {
                        'accountId': '12345',
                        'agentId': 'test-agent-id',
                        'matillionRegion': 'us1',
                    },
                    'image': {'repository': 'nginx', 'tag': 'latest'},
                }
            },
            'hpa': {'maxReplicas': 10, 'metrics': {'target': {'averageValue': '50'}}},
        }

    # reuse TestRunnerChart's render + lookup helpers
    helm_template = TestRunnerChart.helm_template
    find_document_by_kind = TestRunnerChart.find_document_by_kind

    def render_error(self, values):
        """Render, asserting it fails, and return the message helm printed."""
        with pytest.raises(subprocess.CalledProcessError) as exc:
            self.helm_template(values)
        return exc.value.stderr

    def _sa_annotations(self, values):
        documents = self.helm_template(values)
        sa = self.find_document_by_kind(documents, 'ServiceAccount')
        assert sa is not None, "ServiceAccount not rendered"
        return sa.get('metadata', {}).get('annotations') or {}

    def test_gcp_workload_identity_off_without_alternative_fails(self, base_values):
        """The Zebra case: `enabled: false` is the obvious way past the missing-email
        error, and used to install a runner with no identity and no warning."""
        base_values['cloudProvider'] = 'gcp'
        base_values['gcp'] = {'workloadIdentity': {'enabled': False}}

        message = self.render_error(base_values)

        # Names the consequence, not just the misconfiguration.
        assert 'no GCP identity' in message
        assert 'fails at runtime, after a successful install' in message
        # Points at both ways out, and at the terraform output that supplies the email.
        assert 'runner_workload_sa_email' in message
        assert 'gcp.nodeIdentity.enabled=true' in message

    def test_gcp_node_identity_is_the_one_sanctioned_opt_out(self, base_values):
        """Naming the alternative renders — with no annotation, which is the point:
        the pod is deliberately taking the node pool's identity."""
        base_values['cloudProvider'] = 'gcp'
        base_values['gcp'] = {
            'workloadIdentity': {'enabled': False},
            'nodeIdentity': {'enabled': True},
        }

        annotations = self._sa_annotations(base_values)
        assert 'iam.gke.io/gcp-service-account' not in annotations

    def test_gcp_workload_identity_on_still_requires_the_email(self, base_values):
        """The pre-existing `required` is untouched — the guard adds a path, it does
        not replace the one that already worked."""
        base_values['cloudProvider'] = 'gcp'
        base_values['gcp'] = {'workloadIdentity': {'enabled': True, 'serviceAccountEmail': ''}}

        message = self.render_error(base_values)
        assert 'gcp.workloadIdentity.serviceAccountEmail is required' in message

    def test_gcp_workload_identity_happy_path_unchanged(self, base_values):
        base_values['cloudProvider'] = 'gcp'
        base_values['gcp'] = {
            'workloadIdentity': {
                'enabled': True,
                'serviceAccountEmail': 'runner@proj.iam.gserviceaccount.com',
            }
        }

        annotations = self._sa_annotations(base_values)
        assert annotations['iam.gke.io/gcp-service-account'] == 'runner@proj.iam.gserviceaccount.com'

    def test_azure_workload_identity_and_service_principal_both_off_fails(self, base_values):
        """Azure had the same shape as GCP, so it gets the same guard."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {'workloadIdentity': {'enabled': False}}

        message = self.render_error(base_values)
        assert 'no Azure identity' in message
        assert 'azure.servicePrincipal' in message
        assert 'azure.nodeIdentity.enabled=true' in message

    def test_azure_service_principal_satisfies_the_guard(self, base_values):
        """The alternative Azure already had keeps working without a new flag."""
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {
            'workloadIdentity': {'enabled': False},
            'servicePrincipal': {
                'enabled': True,
                'clientId': 'sp-client',
                'clientSecret': 'sp-secret',
                'tenantId': 'sp-tenant',
            },
        }

        annotations = self._sa_annotations(base_values)
        assert 'azure.workload.identity/client-id' not in annotations

    def test_azure_node_identity_satisfies_the_guard(self, base_values):
        base_values['cloudProvider'] = 'azure'
        base_values['azure'] = {
            'workloadIdentity': {'enabled': False},
            'nodeIdentity': {'enabled': True},
        }

        annotations = self._sa_annotations(base_values)
        assert 'azure.workload.identity/client-id' not in annotations

    def test_aws_irsa_and_local_paths_are_unaffected(self, base_values):
        """The guard must not reach AWS: its own `required` already covers it, and a
        second check would break the local-credentials path."""
        assert self._sa_annotations(base_values)['eks.amazonaws.com/role-arn'] \
            == 'arn:aws:iam::123456789012:role/agent'

        base_values['aws'] = {
            'local': {
                'enabled': True,
                'region': 'us-west-2',
                'accessKeyId': 'AKIAEXAMPLE',
                'secretAccessKey': 'example-secret-key',
            }
        }
        base_values['serviceAccount'] = {}
        assert 'eks.amazonaws.com/role-arn' not in self._sa_annotations(base_values)

    def test_shipped_provider_values_files_all_satisfy_the_guard(self):
        """values-azure.yaml / values-gcp.yaml / values-local.yaml must not be the
        thing that trips the guard we just added."""
        for values_file in ('values-azure.yaml', 'values-gcp.yaml', 'values-local.yaml'):
            result = subprocess.run(
                ['helm', 'template', 'test-release', 'runner/helm/runner',
                 '-f', os.path.join('runner/helm/runner', values_file)],
                capture_output=True, text=True,
            )
            assert 'identity' not in result.stderr, f"{values_file}: {result.stderr}"


class TestAzureSubscriptionId:
    """DPCT-2352 — the chart used to emit `AZURE_SUBSCRIPTION_ID`, a name the agent
    has never bound. The agent reads `AZURE_DEFAULT_SUBSCRIPTION_ID`
    (`agent.azure.subscription.id` in cloud-component-runner's
    application-blob-storage.yaml), so `azure.subscriptionId` was inert and there
    was no supported way to pin the subscription on AKS. Left unpinned the agent
    falls back to whichever subscription ARM returns first, which is not stable in
    a multi-subscription tenant and can empty the Key Vault picker.

    The value was also nested inside the `workloadIdentity.enabled` branch, so
    service-principal and node-identity deployments never received it at all.
    """

    @pytest.fixture
    def base_values(self):
        return {
            'cloudProvider': 'azure',
            'config': {'oauthClientId': 'id', 'oauthClientSecret': 'secret'},
            'azure': {'workloadIdentity': {'enabled': True, 'clientId': 'wi-client'}},
            'dpcAgent': {
                'dpcAgent': {
                    'env': {
                        'accountId': '12345',
                        'agentId': 'test-agent-id',
                        'matillionRegion': 'us1',
                    },
                    'image': {'repository': 'nginx', 'tag': 'latest'},
                }
            },
            'hpa': {'maxReplicas': 10, 'metrics': {'target': {'averageValue': '50'}}},
        }

    helm_template = TestRunnerChart.helm_template
    find_document_by_kind = TestRunnerChart.find_document_by_kind

    def _agent_env(self, values):
        """Return the agent container's env as a {name: value} mapping."""
        documents = self.helm_template(values)
        deployment = self.find_document_by_kind(documents, 'Deployment')
        assert deployment is not None, "Deployment not rendered"
        container = deployment['spec']['template']['spec']['containers'][0]
        return {e['name']: e.get('value') for e in container.get('env', [])}

    def test_emits_the_name_the_agent_actually_binds(self, base_values):
        base_values['azure']['subscriptionId'] = 'sub-abc'

        env = self._agent_env(base_values)
        assert env['AZURE_DEFAULT_SUBSCRIPTION_ID'] == 'sub-abc'

    def test_retains_the_legacy_name_for_user_scripts(self, base_values):
        """The old name never reached the agent, but scripts in the container may
        read it, so removing it outright would be a breaking change."""
        base_values['azure']['subscriptionId'] = 'sub-abc'

        env = self._agent_env(base_values)
        assert env['AZURE_SUBSCRIPTION_ID'] == 'sub-abc'

    def test_reaches_service_principal_deployments(self, base_values):
        """Previously nested under workloadIdentity.enabled, so this path got nothing."""
        base_values['azure'] = {
            'workloadIdentity': {'enabled': False},
            'servicePrincipal': {
                'enabled': True,
                'clientId': 'sp-client',
                'clientSecret': 'sp-secret',
                'tenantId': 'sp-tenant',
            },
            'subscriptionId': 'sub-abc',
        }

        env = self._agent_env(base_values)
        assert env['AZURE_DEFAULT_SUBSCRIPTION_ID'] == 'sub-abc'

    def test_reaches_node_identity_deployments(self, base_values):
        base_values['azure'] = {
            'workloadIdentity': {'enabled': False},
            'nodeIdentity': {'enabled': True},
            'subscriptionId': 'sub-abc',
        }

        env = self._agent_env(base_values)
        assert env['AZURE_DEFAULT_SUBSCRIPTION_ID'] == 'sub-abc'

    def test_omitted_entirely_when_unset(self, base_values):
        """Unset must stay unset — an empty string would pin the agent to nothing
        rather than letting it fall back to enumerating subscriptions."""
        env = self._agent_env(base_values)
        assert 'AZURE_DEFAULT_SUBSCRIPTION_ID' not in env
        assert 'AZURE_SUBSCRIPTION_ID' not in env

    def test_not_emitted_for_non_azure_providers(self, base_values):
        base_values['cloudProvider'] = 'aws'
        base_values['serviceAccount'] = {'roleArn': 'arn:aws:iam::123456789012:role/agent'}
        base_values['azure'] = {'subscriptionId': 'sub-abc'}

        env = self._agent_env(base_values)
        assert 'AZURE_DEFAULT_SUBSCRIPTION_ID' not in env


class TestQueueAdapterAws:
    """Queue adapter on EKS (queueAdapter.aws.*) — DPC-57541."""

    helm_template = TestRunnerChart.helm_template

    @pytest.fixture
    def base_values(self):
        return {
            'cloudProvider': 'aws',
            'config': {'oauthClientId': 'id', 'oauthClientSecret': 'secret'},
            'serviceAccount': {'roleArn': 'arn:aws:iam::123456789012:role/agent'},
            'dpcAgent': {
                'dpcAgent': {
                    'env': {'accountId': '12345', 'agentId': 'test-agent-id', 'matillionRegion': 'us1'},
                    'image': {'repository': 'nginx', 'tag': 'latest'},
                }
            },
            'hpa': {'maxReplicas': 10, 'metrics': {'target': {'averageValue': '50'}}},
        }

    def enabled_values(self, base_values, **aws):
        v = dict(base_values)
        v['queueAdapter'] = {
            'enabled': True,
            'image': {'repository': 'public.ecr.aws/matillion/maia-queue-adapter-eks', 'tag': '1.2.3'},
            'aws': {
                'roleArn': 'arn:aws:iam::123456789012:role/queue-adapter',
                'region': 'eu-west-1',
                'queueUrl': 'https://sqs.eu-west-1.amazonaws.com/123456789012/q',
                'dlqUrl': 'https://sqs.eu-west-1.amazonaws.com/123456789012/q-dlq',
                **aws,
            },
        }
        return v

    def _adapter_docs(self, documents):
        return {d['kind']: d for d in documents
                if 'queue-adapter' in d.get('metadata', {}).get('name', '')}

    def _env(self, container):
        return {e['name']: e.get('value') for e in container['env']}

    def _render_error(self, values):
        with pytest.raises(subprocess.CalledProcessError) as exc:
            self.helm_template(values)
        return exc.value.stderr

    def test_disabled_by_default_renders_nothing(self, base_values):
        assert self._adapter_docs(self.helm_template(base_values)) == {}

    def test_default_mode_is_a_deployment_without_keda(self, base_values):
        docs = self._adapter_docs(self.helm_template(self.enabled_values(base_values)))
        assert set(docs) == {'ServiceAccount', 'Deployment'}
        assert docs['Deployment']['spec']['replicas'] == 1

    def test_azure_resources_are_not_rendered_on_aws(self, base_values):
        docs = self.helm_template(self.enabled_values(base_values, mode='scaledJob'))
        triggers = [t['type'] for d in docs if d['kind'] == 'ScaledJob' for t in d['spec']['triggers']]
        assert triggers == ['aws-sqs-queue']

    def test_service_account_uses_the_adapter_irsa_role(self, base_values):
        sa = self._adapter_docs(self.helm_template(self.enabled_values(base_values)))['ServiceAccount']
        assert sa['metadata']['annotations'] == {
            'eks.amazonaws.com/role-arn': 'arn:aws:iam::123456789012:role/queue-adapter'}
        assert 'azure.workload.identity/use' not in sa['metadata']['labels']

    def test_deployment_runs_the_loop_with_queue_settings(self, base_values):
        dep = self._adapter_docs(self.helm_template(self.enabled_values(base_values)))['Deployment']
        pod = dep['spec']['template']['spec']
        container = pod['containers'][0]
        env = self._env(container)
        assert container['image'] == 'public.ecr.aws/matillion/maia-queue-adapter-eks:1.2.3'
        assert env['MATILLION_AWS_RUN_MODE'] == 'loop'
        assert env['AWS_REGION'] == env['MATILLION_AWS_REGION'] == 'eu-west-1'
        assert env['MATILLION_AWS_QUEUE_URL'].endswith('/q')
        assert env['MATILLION_AWS_DLQ_URL'].endswith('/q-dlq')
        assert pod['serviceAccountName'].endswith('-queue-adapter-sa')
        assert 'restartPolicy' not in pod
        assert 'livenessProbe' in container
        assert container['securityContext']['readOnlyRootFilesystem'] is True

    def test_dlq_env_omitted_when_unset(self, base_values):
        dep = self._adapter_docs(self.helm_template(self.enabled_values(base_values, dlqUrl='')))['Deployment']
        assert 'MATILLION_AWS_DLQ_URL' not in self._env(dep['spec']['template']['spec']['containers'][0])

    def test_autoscale_adds_scaledobject_and_drops_replicas(self, base_values):
        docs = self._adapter_docs(self.helm_template(self.enabled_values(base_values, autoscale=True)))
        assert set(docs) == {'ServiceAccount', 'Deployment', 'ScaledObject', 'TriggerAuthentication'}
        assert 'replicas' not in docs['Deployment']['spec']
        trigger = docs['ScaledObject']['spec']['triggers'][0]
        assert trigger['type'] == 'aws-sqs-queue'
        assert trigger['metadata']['scaleOnInFlight'] == 'true'
        assert trigger['authenticationRef']['name'].endswith('-queue-adapter-auth')

    def test_scaled_job_drains_and_uses_workload_identity(self, base_values):
        docs = self._adapter_docs(self.helm_template(self.enabled_values(base_values, mode='scaledJob')))
        assert set(docs) == {'ServiceAccount', 'ScaledJob', 'TriggerAuthentication'}
        pod = docs['ScaledJob']['spec']['jobTargetRef']['template']['spec']
        assert self._env(pod['containers'][0])['MATILLION_AWS_RUN_MODE'] == 'drain'
        assert pod['restartPolicy'] == 'Never'
        assert 'livenessProbe' not in pod['containers'][0]
        assert docs['TriggerAuthentication']['spec']['podIdentity'] == {
            'provider': 'aws', 'identityOwner': 'workload'}

    @pytest.mark.parametrize('key,message', [
        ('queueUrl', 'queueAdapter.aws.queueUrl is required'),
        ('region', 'queueAdapter.aws.region is required'),
        ('roleArn', 'queueAdapter.aws.roleArn is required'),
    ])
    def test_required_values(self, base_values, key, message):
        assert message in self._render_error(self.enabled_values(base_values, **{key: ''}))

    def test_rejects_unknown_mode(self, base_values):
        assert 'must be deployment or scaledJob' in self._render_error(
            self.enabled_values(base_values, mode='cronJob'))
