/** @type {import('next').NextConfig} */
const nextConfig = {
  webpack: (config, { isServer }) => {
    // Add externals for packages with native dependencies that should be dynamically imported
    if (isServer) {
      config.externals = config.externals || [];
      config.externals.push({
        'textract': 'commonjs textract',
        'mammoth': 'commonjs mammoth',
        // unzipper 0.12 (through @verdikta/common from 1.10.0-beacon.2) names this optional S3 client
        // inside Open.s3_v3, which nothing here calls. It is not installed, and webpack fails the
        // whole route on a module it cannot resolve: left as a runtime require, it is never reached.
        '@aws-sdk/client-s3': 'commonjs @aws-sdk/client-s3',
      });
    }
    
    return config;
  },
  // Enable instrumentation for custom error filtering
  experimental: {
    instrumentationHook: true,
  },
  // Suppress noisy server action errors in development
  onDemandEntries: {
    maxInactiveAge: 60 * 1000,
    pagesBufferLength: 5,
  },
  // Custom logging to suppress specific error patterns
  logging: {
    fetches: {
      fullUrl: false,
    },
  },
};

export default nextConfig;
