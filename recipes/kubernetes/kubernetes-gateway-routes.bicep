// Publishes a Radius.Compute/routes resource through a Gateway API HTTPRoute. The application declares
// which container answers which path; the platform, through the Recipe Pack, decides how: the Gateway,
// the host name and the certificate. A container with no route stays cluster-internal.
//
// The route names its destination by container resource ID, container name and port. The Service it
// points at is the one recipes/kubernetes/kubernetes-containers.bicep creates for that container:
// '<resource name>-<container name>', listening on the container port.
//
// Supported: kind HTTP, matched on httpPath (prefix). A route can't match on headers, method or
// query parameters here, so a match that asks for them is left out rather than published more broadly
// than the application intended. A route left with no rule fails the deployment: an HTTPRoute with no
// rules would match every request on its listener. Routes are published only over HTTPS, on the
// Gateway's https listener; its http listener is the platform's, for the redirect to HTTPS. With no
// gatewayName, nothing is published, and the app is reached through kubectl port-forward.

@description('Radius context object passed into the recipe.')
param context object

@description('Gateway that publishes the route, on its listener named https, with Strict-Transport-Security on every response. Empty publishes nothing.')
param gatewayName string = ''

@description('Namespace of the Gateway. Empty is the application namespace.')
param gatewayNamespace string = ''

@description('Host name the route answers on when it names none. Empty answers on any host, such as a bare IP address.')
param ingressHost string = ''

@description('The TLS Secret the Gateway\'s https listener serves; the listener serves its own certificate. Required with gatewayName: routes are published only over HTTPS.')
param ingressTlsSecretName string = ''

extension kubernetes with {
  kubeConfig: ''
  namespace: context.runtime.kubernetes.namespace
} as kubernetes

var namespace = context.runtime.kubernetes.namespace
var routeName = toLower(context.resource.name)
var routeKind = context.resource.properties.?kind ?? 'HTTP'
var rules = context.resource.properties.rules

// Hosts the route asks for win over the platform's default.
var routeHostnames = context.resource.properties.?hostnames ?? []
var hosts = !empty(routeHostnames) ? routeHostnames : (empty(ingressHost) ? [] : [ ingressHost ])

var hstsFilters = [
  {
    type: 'ResponseHeaderModifier'
    responseHeaderModifier: {
      set: [
        {
          name: 'Strict-Transport-Security'
          value: 'max-age=31536000; includeSubDomains'
        }
      ]
    }
  }
]

var gatewayRules = routeKind != 'HTTP' ? [] : filter(map(rules, rule => {
  matches: map(filter(rule.matches, match => empty(match.?httpHeaders ?? []) && empty(match.?httpQueryParams ?? []) && empty(match.?httpMethod ?? '')), match => {
    path: {
      type: 'PathPrefix'
      value: empty(match.?httpPath ?? '') ? '/' : match.httpPath
    }
  })
  backendRefs: [
    {
      name: '${toLower(last(split(rule.destinationContainer.resourceId, '/')))}-${toLower(rule.destinationContainer.containerName)}'
      port: rule.destinationContainer.containerPort
    }
  ]
  filters: hstsFilters
}), rule => !empty(rule.matches))

resource httpRoute 'gateway.networking.k8s.io/HTTPRoute@v1' = if (!empty(gatewayName)) {
  metadata: {
    name: routeName
    namespace: namespace
    labels: {
      'radapp.io/resource': context.resource.name
      'radapp.io/application': context.application == null ? '' : context.application.name
    }
  }
  spec: union(
    {
      parentRefs: [
        union(
          {
            name: gatewayName
            sectionName: empty(ingressTlsSecretName)
              ? fail('Route \'${context.resource.name}\' can\'t be published: the Recipe Pack names Gateway \'${gatewayName}\' but no ingressTlsSecretName, and routes are published only over HTTPS.')
              : 'https'
          },
          empty(gatewayNamespace) ? {} : { namespace: gatewayNamespace }
        )
      ]
      rules: !empty(gatewayName) && empty(gatewayRules)
        ? fail('Route \'${context.resource.name}\' has no rule the Gateway can publish: only kind HTTP, matched on httpPath, is supported.')
        : gatewayRules
    },
    empty(hosts) ? {} : { hostnames: hosts }
  )
}

output result object = {
  resources: empty(gatewayName) ? [] : [
    '/planes/kubernetes/local/namespaces/${namespace}/providers/gateway.networking.k8s.io/HTTPRoute/${routeName}'
  ]
  values: empty(gatewayName) ? {} : {
    listener: union(
      empty(hosts) ? {} : { hostname: hosts[0] },
      {
        port: 443
        protocol: 'HTTPS'
      }
    )
  }
}
