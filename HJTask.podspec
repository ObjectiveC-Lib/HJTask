Pod::Spec.new do |s|
  s.name            = 'HJTask'
  s.version         = '2.0.0'
  
  s.ios.deployment_target     = '15.0'
  s.osx.deployment_target     = '12.0'
  s.tvos.deployment_target    = '15.0'
  s.watchos.deployment_target = '8.0'
  
  s.summary         = 'NSOperation based task manager: cancel by key or task, replace by key, concurrency limit, coalesced progress.'
  s.homepage        = 'https://github.com/ObjectiveC-Lib/HJTask'
  s.source          = { :git => 'https://github.com/ObjectiveC-Lib/HJTask.git', :tag => s.version }
  s.license         = { :type => 'MIT', :file => 'LICENSE' }
  s.author          = { 'navy' => 'lzxy169@gmail.com' }
  
  s.requires_arc    = true
  s.framework       = 'Foundation'
  s.ios.framework   = 'UIKit'
  s.tvos.framework  = 'UIKit'
  
  s.source_files         = 'HJTask/**/*.{h,m}'
  s.public_header_files  = 'HJTask/include/HJTask/*.h'
  s.private_header_files = 'HJTask/HJTaskOperation.h'
  
end
